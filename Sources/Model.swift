import AVFoundation
import Foundation
import MediaPlayer
import UIKit

private struct ZenHistoryFile: Codable {
    var played: [Int]
    var artists: [String]
}

@MainActor
final class Model: ObservableObject {
    enum ViewMode {
        case zen
        case search
        case likes
    }

    @Published var query = ""
    @Published var results: [Track] = []
    @Published var likes: [StoredTrack] = []
    @Published var view: ViewMode = .zen
    @Published var source: ViewMode = .search
    @Published var selected = 0
    @Published var current: Track?
    @Published var status: String?
    @Published var searching = false
    @Published var artwork: UIImage?
    @Published var position: Double = 0
    @Published var duration: Double = 0
    @Published var playing = false
    @Published var volume: Double
    @Published var cached = false
    @Published var zen = ZenState()

    private let api = SoundCloudAPI.shared
    private let cache = Cache.shared
    private let player = Player()
    private var searchTask: Task<Void, Never>?
    private var playTask: Task<Void, Never>?
    private var artworkTask: Task<Void, Never>?
    private var zenTask: Task<Void, Never>?
    private var playSerial = 0
    private var failStreak = 0
    private var playStartedAt = Date()
    private var loggedStart = false
    private var loggedStall = false
    private var endHandled = false
    private var durationPublished = false
    private var resumeAfterInterruption = false
    private var cacheRetryID: Int?
    private var zenWaiting = false
    private var zenRefilling = false
    private var zenGeneration = 0

    private static var zenHistoryURL: URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("zen_history.json")
    }

    init() {
        let stored = UserDefaults.standard.object(forKey: "volume") as? Double
        volume = stored ?? 0.6

        player.onPosition = { [weak self] position, duration in
            guard let self else { return }
            self.position = position
            if duration > 0 { self.duration = duration }
            self.playing = self.player.isPlaying
            if position > 1 {
                self.failStreak = 0
                self.cacheRetryID = nil
            }
            if !self.loggedStall, Date().timeIntervalSince(self.playStartedAt) > 2.5, position < 0.1 {
                self.loggedStall = true
                Log.write("stall id=\(self.current?.id ?? -1) cached=\(self.cached) status=\(self.player.itemStatus)")
            }
            if self.cached, let track = self.current, self.cacheRetryID != track.id,
               Date().timeIntervalSince(self.playStartedAt) > 6, position < 0.1 {
                self.cacheRetryID = track.id
                self.cached = false
                self.cache.remove(track.id)
                Log.write("cached stall, dropping cache id=\(track.id)")
                self.play(track)
                return
            }
            if duration > 0, !self.durationPublished {
                self.durationPublished = true
                self.updateNowPlaying()
            }
            if position > 0.4, !self.loggedStart {
                self.loggedStart = true
                let ms = Int(Date().timeIntervalSince(self.playStartedAt) * 1000)
                Log.write("started id=\(self.current?.id ?? -1) after \(ms)ms cached=\(self.cached)")
            }
            if self.playing, self.duration > 1, position >= self.duration - 0.6 {
                self.handleEnd(reason: "timer")
            }
        }
        player.onEnd = { [weak self] item in
            guard let self, let item, item === self.player.currentItem else { return }
            self.handleEnd(reason: "notification")
        }
        player.onFail = { [weak self] item in
            guard let self, let item, item === self.player.currentItem else { return }
            Log.write("track failed id=\(self.current?.id ?? -1)")
            self.finish(success: false)
        }
        player.setVolume(Float(volume))
        Self.removeLegacyLocalFiles()
        likes = Self.loadLikes()
        let history = Self.loadZenHistory()
        zen.loadHistory(played: history.played, artists: history.artists)
        setupRemoteCommands()
        setupSessionObservers()
        Log.write("app start build=1.4.2 likes=\(likes.count)")
    }

    var visible: [Track] {
        switch view {
        case .zen: return zen.queue
        case .search: return results
        case .likes: return likes.map(\.track)
        }
    }

    var hint: String {
        if let status { return status }
        if zen.loading { return "TUNING" }
        if searching { return "SEARCHING" }
        return cached ? "CACHED" : ""
    }

    func setView(_ mode: ViewMode) {
        guard view != mode else { return }
        view = mode
        selected = 0
    }

    func toggleView() {
        switch view {
        case .zen: setView(.search)
        case .search: setView(.likes)
        case .likes: setView(.zen)
        }
    }

    func setQuery(_ text: String) {
        guard query != text else { return }
        query = text
        scheduleSearch()
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func scheduleSearch() {
        searchTask?.cancel()
        let text = trimmedQuery
        guard text.count >= 2 else {
            results = []
            searching = false
            return
        }
        searchTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.runSearch(text)
        }
    }

    private func runSearch(_ text: String) async {
        searching = true
        defer {
            if self.trimmedQuery == text { searching = false }
        }
        do {
            let found = try await api.search(text)
            guard !Task.isCancelled, trimmedQuery == text else { return }
            results = found
            selected = 0
            status = nil
            Log.write("search ok q=\(text) n=\(found.count)")
        } catch {
            guard !Task.isCancelled, trimmedQuery == text else { return }
            results = []
            status = "NO CONNECTION"
            Log.write("search error q=\(text): \(error.localizedDescription)")
        }
    }

    func playSelected() {
        guard selected < visible.count else { return }
        resetZenIfNeeded()
        source = view
        cacheRetryID = nil
        play(visible[selected])
    }

    func play(_ track: Track) {
        playSerial += 1
        let serial = playSerial
        playTask?.cancel()

        if source == .zen {
            zen.recordStarted(track)
            saveZenHistory()
        }

        current = track
        playStartedAt = Date()
        loggedStart = false
        loggedStall = false
        endHandled = false
        durationPublished = false
        status = "LOADING"
        artwork = nil
        position = 0
        duration = Double(track.duration)
        cached = false
        loadArtwork(track)

        if let file = cache.hit(track.id) {
            cached = true
            player.play(url: file)
            status = nil
            Log.write("play cached id=\(track.id)")
            updateNowPlaying()
            return
        }

        playTask = Task { [weak self] in
            guard let self else { return }
            do {
                let full = track.media.isEmpty ? try await self.api.track(id: track.id) : track
                let url = try await self.api.streamURL(for: full)
                guard serial == self.playSerial, !Task.isCancelled else { return }
                self.current = full
                self.player.play(url: url)
                self.status = nil
                self.updateNowPlaying()
                self.download(id: full.id, url: url)
            } catch {
                guard serial == self.playSerial else { return }
                self.status = "TRACK UNAVAILABLE"
                Log.write("resolve error id=\(track.id): \(error.localizedDescription)")
                self.finish(success: false)
            }
        }
    }

    private func download(id: Int, url: URL) {
        guard cache.hit(id) == nil, !cache.isBusy(id) else { return }
        Task.detached(priority: .utility) { [weak self] in
            let ok = await Cache.shared.download(id: id, from: url)
            guard ok else { return }
            await MainActor.run {
                guard let self, self.current?.id == id else { return }
                self.cached = true
            }
        }
    }

    private func handleEnd(reason: String) {
        guard !endHandled else { return }
        endHandled = true
        Log.write(
            "end \(reason) id=\(current?.id ?? -1) pos=\(Int(position)) dur=\(Int(duration)) "
            + "next=\(selected + 1)/\(visible.count)"
        )
        finish(success: position > 1)
    }

    private func finish(success: Bool) {
        if success {
            failStreak = 0
            if source == .zen {
                advanceZen(skipped: false)
            } else {
                advance()
            }
            return
        }
        if cached, let track = current, cacheRetryID != track.id {
            cacheRetryID = track.id
            cached = false
            cache.remove(track.id)
            Log.write("cached failure, retry stream id=\(track.id)")
            play(track)
            return
        }
        failStreak += 1
        if failStreak >= (source == .zen ? 5 : 2) {
            status = "TRACK UNAVAILABLE"
            player.stop()
            playing = false
            updateNowPlaying()
            Log.write("giving up after \(failStreak) failures")
            return
        }
        if source == .zen {
            zen.markFailed()
            advanceZen(skipped: false)
        } else {
            advance()
        }
    }

    private func loadArtwork(_ track: Track) {
        guard let raw = track.artwork, let url = URL(string: raw) else { return }
        artworkTask?.cancel()
        artworkTask = Task { [weak self] in
            guard let (data, _) = try? await URLSession.shared.data(from: url) else { return }
            guard !Task.isCancelled else { return }
            self?.artwork = UIImage(data: data)
            self?.updateNowPlaying()
        }
    }

    func togglePlay() {
        player.toggle()
        playing = player.isPlaying
        updateNowPlaying()
    }

    func seek(by delta: Double) {
        let target = min(max(0, position + delta), duration > 0 ? duration : .greatestFiniteMagnitude)
        player.seek(target)
        position = target
    }

    func seek(toFraction fraction: Double) {
        guard duration > 0 else { return }
        let target = duration * min(max(0, fraction), 1)
        player.seek(target)
        position = target
        updateNowPlaying()
    }

    func setVolume(_ value: Double) {
        volume = min(max(0, value), 1)
        player.setVolume(Float(volume))
        UserDefaults.standard.set(volume, forKey: "volume")
    }

    func advance(skipped: Bool = false) {
        if source == .zen {
            advanceZen(skipped: skipped)
            return
        }
        guard !visible.isEmpty else { return }
        selected = (selected + 1) % visible.count
        Log.write("advance to index=\(selected) id=\(visible[selected].id)")
        play(visible[selected])
    }

    func skip() {
        advance(skipped: true)
    }

    func goBack() {
        if source == .zen {
            if let track = zen.previous() {
                play(track)
            }
            return
        }
        guard !visible.isEmpty else { return }
        selected = (selected - 1 + visible.count) % visible.count
        Log.write("back to index=\(selected) id=\(visible[selected].id)")
        play(visible[selected])
    }

    func select(_ index: Int) {
        guard index < visible.count else { return }
        resetZenIfNeeded()
        selected = index
        source = view
        cacheRetryID = nil
        Log.write("tap index=\(index) id=\(visible[index].id) view=\(view)")
        play(visible[index])
    }

    private func resetZenIfNeeded() {
        guard view != .zen else { return }
        zenGeneration += 1
        zenWaiting = false
        zenRefilling = false
        var empty = ZenState()
        empty.loadHistory(played: zen.history, artists: zen.historyArtists)
        zen = empty
    }

    func isLiked(_ id: Int) -> Bool {
        likes.contains { $0.id == id }
    }

    func toggleLike() {
        guard selected < visible.count else { return }
        toggleLike(visible[selected])
    }

    func toggleLikeCurrent() {
        guard let track = current else { return }
        let liked = toggleLike(track)
        if source == .zen {
            zen.onLike(track, liked: liked)
        }
    }

    @discardableResult
    private func toggleLike(_ track: Track) -> Bool {
        let liked: Bool
        if let index = likes.firstIndex(where: { $0.id == track.id }) {
            likes.remove(at: index)
            liked = false
        } else {
            likes.insert(StoredTrack(track), at: 0)
            liked = true
        }
        Self.saveLikes(likes)
        if view == .likes {
            selected = min(selected, max(0, likes.count - 1))
        }
        Log.write("like id=\(track.id) total=\(likes.count)")
        return liked
    }

    func likesDocumentData() -> Data {
        LikesTransfer.encode(likes)
    }

    @discardableResult
    func importLikes(data: Data) -> Int {
        let incoming = LikesTransfer.decode(data)
        var added = 0
        for item in incoming where !likes.contains(where: { $0.id == item.id }) {
            likes.append(item)
            added += 1
        }
        if added > 0 {
            Self.saveLikes(likes)
        }
        status = "IMPORTED \(added)"
        Log.write("import likes: \(added) of \(incoming.count)")
        return added
    }

    func clearCache() {
        cache.clear()
        cached = false
        status = "CACHE CLEARED"
    }

    func clearZenHistory() {
        zenGeneration += 1
        zenWaiting = false
        zenRefilling = false
        zen.clearHistory()
        zen.finishLoading()
        saveZenHistory()
        status = "ZEN HISTORY CLEARED"
    }

    // MARK: - ZEN

    func zenToggle() {
        if zen.loading { return }
        if zen.active, zen.current != nil {
            togglePlay()
        } else {
            zenStart()
        }
    }

    func zenStart() {
        guard !likes.isEmpty else {
            status = "LIKE TRACKS FIRST"
            return
        }
        zenTask?.cancel()
        zenGeneration += 1
        let generation = zenGeneration
        zenWaiting = false
        zenRefilling = false
        let historyIDs = zen.history
        let historyArtists = zen.historyArtists
        var fresh = ZenState()
        fresh.loadHistory(played: historyIDs, artists: historyArtists)
        fresh.beginLoading()
        zen = fresh
        status = "TUNING"

        let starting = likes
        zenTask = Task { [weak self] in
            guard let self else { return }
            let hydrated = await self.hydrateLikes(starting)
            guard !Task.isCancelled else { return }
            self.likes = hydrated
            Self.saveLikes(hydrated)

            let liked = hydrated.map(\.track)
            var state = ZenState()
            state.loadHistory(played: historyIDs, artists: historyArtists)
            guard state.begin(likes: liked) else {
                var empty = ZenState()
                empty.loadHistory(played: historyIDs, artists: historyArtists)
                self.zen = empty
                self.status = "LIKE TRACKS FIRST"
                return
            }
            state = await self.fillZen(state, likes: liked, rounds: 1)
            if state.queue.isEmpty {
                state = await self.fillZen(state, likes: liked, rounds: 2)
            }
            guard !Task.isCancelled, self.zenGeneration == generation else { return }
            guard let track = state.current else {
                var empty = ZenState()
                empty.loadHistory(played: historyIDs, artists: historyArtists)
                self.zen = empty
                self.status = "ZEN: NOTHING FOUND"
                return
            }
            state.finishLoading()
            self.zen = state
            self.saveZenHistory()
            self.source = .zen
            self.zenWaiting = false
            self.play(track)
            self.zenRefillIfNeeded()
        }
    }

    private func hydrateLikes(_ items: [StoredTrack]) async -> [StoredTrack] {
        let ids = items
            .filter { ($0.genre ?? "").isEmpty && ($0.tags ?? "").isEmpty }
            .map(\.id)
        guard !ids.isEmpty, let full = try? await api.tracks(ids: ids) else {
            return items
        }
        var byID = Dictionary(uniqueKeysWithValues: full.map { ($0.id, $0) })
        return items.map { item in
            guard let track = byID.removeValue(forKey: item.id) else { return item }
            var copy = item
            if (copy.genre ?? "").isEmpty { copy.genre = track.genre }
            if (copy.tags ?? "").isEmpty { copy.tags = track.tags }
            return copy
        }
    }

    private func fillZen(_ start: ZenState, likes: [Track], rounds: Int) async -> ZenState {
        var state = start
        for attempt in 0..<4 {
            if attempt > 0 {
                state.forgetOldestHistory(100)
            }
            for _ in 0..<rounds {
                if state.queue.count >= ZenState.queueTarget { break }
                guard let genre = state.nextGenre() else { break }
                let seeds = likes.filter {
                    Genre.bucket(genre: $0.genre, tags: $0.tags) == genre
                }
                let seedIDs = seeds.prefix(2).map(\.id)
                let genreQuery = genre.query
                let api = self.api
                var candidates: [Track] = []

                // Related seeds and genre search are independent; run them
                // together so the first track does not wait for a full chain.
                await withTaskGroup(of: [Track].self) { group in
                    for id in seedIDs {
                        group.addTask {
                            (try? await api.related(to: id, limit: 20)) ?? []
                        }
                    }
                    if genre != .other {
                        group.addTask {
                            (try? await api.search(genreQuery, limit: 20)) ?? []
                        }
                    }
                    for await part in group {
                        candidates += part
                    }
                }
                state.enqueue(candidates, target: genre)
            }
            if !state.queue.isEmpty {
                break
            }
            if state.history.isEmpty {
                break
            }
        }
        if state.queue.isEmpty {
            let ids = likes.prefix(3).map(\.id)
            let api = self.api
            var candidates: [Track] = []
            await withTaskGroup(of: [Track].self) { group in
                for id in ids {
                    group.addTask {
                        (try? await api.related(to: id, limit: 20)) ?? []
                    }
                }
                for await part in group {
                    candidates += part
                }
            }
            state.enqueue(candidates, target: .other)
        }
        return state
    }

    private func advanceZen(skipped: Bool) {
        let next: Track?
        if skipped {
            next = zen.skip()
        } else {
            next = zen.next()
        }
        if let track = next {
            source = .zen
            zenWaiting = false
            play(track)
            zenRefillIfNeeded()
        } else {
            zenWaiting = true
            status = "TUNING"
            zenRefillIfNeeded()
        }
    }

    private func zenRefillIfNeeded() {
        guard zen.active, !zen.loading, !zenRefilling, zen.needsRefill else { return }
        zenRefilling = true
        let generation = zenGeneration
        let snapshot = zen
        let tracks = likes.map(\.track)
        zenTask = Task { [weak self] in
            guard let self else { return }
            var updated = await self.fillZen(snapshot, likes: tracks, rounds: 2)
            updated.finishLoading()
            guard !Task.isCancelled, self.zenGeneration == generation else { return }
            self.zenRefilling = false
            self.zen.mergeQueue(updated)
            self.saveZenHistory()
            if self.zenWaiting {
                if let track = self.zen.next() {
                    self.zenWaiting = false
                    self.source = .zen
                    self.play(track)
                    self.zenRefillIfNeeded()
                } else {
                    self.zenWaiting = false
                    var empty = ZenState()
                    empty.loadHistory(
                        played: self.zen.history,
                        artists: self.zen.historyArtists
                    )
                    self.zen = empty
                    self.status = "ZEN: NOTHING FOUND"
                }
            }
        }
    }

    private static func loadZenHistory() -> ZenHistoryFile {
        guard let data = try? Data(contentsOf: zenHistoryURL),
              let decoded = try? JSONDecoder().decode(ZenHistoryFile.self, from: data) else {
            return ZenHistoryFile(played: [], artists: [])
        }
        return decoded
    }

    private func saveZenHistory() {
        let file = ZenHistoryFile(played: zen.history, artists: zen.historyArtists)
        guard let data = try? JSONEncoder().encode(file) else { return }
        try? data.write(to: Self.zenHistoryURL, options: .atomic)
    }

    private static func removeLegacyLocalFiles() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        for name in ["uploaded", "uploaded.json", "artwork"] {
            try? FileManager.default.removeItem(at: docs.appendingPathComponent(name))
        }
    }

    // MARK: - system integration

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()

        _ = center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.remotePlay() }
            return .success
        }
        _ = center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.remotePause() }
            return .success
        }
        _ = center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.remoteToggle() }
            return .success
        }
        _ = center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skip() }
            return .success
        }
        _ = center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.goBack() }
            return .success
        }
        _ = center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            Task { @MainActor in self?.seekTo(seconds: event.positionTime) }
            return .success
        }
        _ = center.likeCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.toggleLikeCurrent() }
            return .success
        }

        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.nextTrackCommand.isEnabled = true
        center.previousTrackCommand.isEnabled = true
        center.changePlaybackPositionCommand.isEnabled = true
        center.likeCommand.isEnabled = true
    }

    private func setupSessionObservers() {
        let center = NotificationCenter.default
        center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            Task { @MainActor in self?.handleInterruption(note) }
        }
        center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            Task { @MainActor in self?.handleRouteChange(note) }
        }
    }

    private func handleInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            resumeAfterInterruption = playing
            player.pause()
            playing = false
            updateNowPlaying()
            Log.write("interruption began, resume=\(resumeAfterInterruption)")
        case .ended:
            let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt)
                .map { AVAudioSession.InterruptionOptions(rawValue: $0) } ?? []
            if options.contains(.shouldResume), resumeAfterInterruption {
                resumeAfterInterruption = false
                try? AVAudioSession.sharedInstance().setActive(true)
                player.play()
                playing = true
                updateNowPlaying()
                Log.write("interruption ended, resumed")
            }
        @unknown default:
            break
        }
    }

    private func handleRouteChange(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
        if reason == .oldDeviceUnavailable {
            player.pause()
            playing = false
            updateNowPlaying()
            Log.write("headphones disconnected, paused")
        }
    }

    private func remotePlay() {
        try? AVAudioSession.sharedInstance().setActive(true)
        player.play()
        playing = true
        updateNowPlaying()
    }

    private func remotePause() {
        player.pause()
        playing = false
        updateNowPlaying()
    }

    private func remoteToggle() {
        player.toggle()
        playing = player.isPlaying
        updateNowPlaying()
    }

    func seekTo(seconds: Double) {
        let target = min(max(0, seconds), duration > 0 ? duration : seconds)
        player.seek(target)
        position = target
        updateNowPlaying()
    }

    private func updateNowPlaying() {
        guard let track = current else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPMediaItemPropertyPlaybackDuration: duration > 0 ? duration : Double(track.duration),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue
        ]
        if let image = artwork {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    // MARK: - likes storage

    private static var likesURL: URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("likes.json")
    }

    private static func loadLikes() -> [StoredTrack] {
        guard let data = try? Data(contentsOf: likesURL),
              let decoded = try? JSONDecoder().decode([StoredTrack].self, from: data)
        else { return [] }
        return decoded
    }

    private static func saveLikes(_ likes: [StoredTrack]) {
        guard let data = try? JSONEncoder().encode(likes) else { return }
        try? data.write(to: likesURL, options: .atomic)
    }
}
