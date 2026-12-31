import Foundation

struct Transcoding: Equatable {
    let url: String
    let preset: String
    let proto: String
}

struct Track: Identifiable, Equatable {
    let id: Int
    var title: String
    var artist: String
    var artistKey: String
    var duration: Int
    var permalink: String
    var artwork: String?
    var genre: String
    var tags: String
    var media: [Transcoding]
    var authorization: String
    var uploaderID: Int? = nil
}

struct StoredTrack: Codable, Equatable {
    var id: Int
    var title: String
    var artist: String
    var duration: Int
    var permalink: String
    var artwork: String?
    var genre: String?
    var tags: String?
    var uploaderID: Int?
    var artistKey: String?

    var track: Track {
        let key = artistKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return Track(
            id: id,
            title: title,
            artist: artist,
            artistKey: key.isEmpty ? artist : key,
            duration: duration,
            permalink: permalink,
            artwork: artwork,
            genre: genre ?? "",
            tags: tags ?? "",
            media: [],
            authorization: "",
            uploaderID: uploaderID
        )
    }

    init(
        id: Int,
        title: String,
        artist: String,
        duration: Int,
        permalink: String,
        artwork: String?,
        genre: String? = nil,
        tags: String? = nil,
        uploaderID: Int? = nil,
        artistKey: String? = nil
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.duration = duration
        self.permalink = permalink
        self.artwork = artwork
        self.genre = genre
        self.tags = tags
        self.uploaderID = uploaderID
        self.artistKey = artistKey
    }

    init(_ track: Track) {
        id = track.id
        title = track.title
        artist = track.artist
        duration = track.duration
        permalink = track.permalink
        artwork = track.artwork
        genre = track.genre
        tags = track.tags
        uploaderID = track.uploaderID
        artistKey = track.artistKey
    }
}

enum LikesHydration {
    static func idsToFetch(_ items: [StoredTrack]) -> [Int] {
        items.filter { needsFetch($0) }.map(\.id)
    }

    static func merge(_ items: [StoredTrack], full: [Track]) -> [StoredTrack] {
        let byID = Dictionary(full.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return items.map { item in
            guard needsFetch(item), let track = byID[item.id] else { return item }
            var copy = item
            if copy.uploaderID == nil { copy.uploaderID = track.uploaderID }
            if isBlank(copy.artistKey) { copy.artistKey = track.artistKey }
            return copy
        }
    }

    private static func needsFetch(_ item: StoredTrack) -> Bool {
        item.uploaderID == nil || isBlank(item.artistKey)
    }

    private static func isBlank(_ value: String?) -> Bool {
        (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

struct APIUser: Decodable {
    let id: Int?
    let username: String?
}

struct APIMedia: Decodable {
    struct Item: Decodable {
        struct Format: Decodable {
            let proto: String?
            enum CodingKeys: String, CodingKey { case proto = "protocol" }
        }
        let url: String?
        let preset: String?
        let format: Format?
    }
    let transcodings: [Item]?
}

struct APITrack: Decodable {
    let id: Int?
    let title: String?
    let duration: Double?
    let permalink_url: String?
    let artwork_url: String?
    let user: APIUser?
    let media: APIMedia?
    let track_authorization: String?
    let genre: String?
    let tag_list: String?
    let publisher_metadata: APIPublisher?
}

struct APIPublisher: Decodable {
    let artist: String?
}

private struct SearchResponse: Decodable {
    let collection: [APITrack]?
    let next_href: String?
}

private struct APIUserLike: Decodable {
    let kind: String?
    let track: APITrack?
}

private struct LikesResponse: Decodable {
    let collection: [APIUserLike]?
}

final class SoundCloudAPI {
    static let shared = SoundCloudAPI()

    private let fallbackClientID = "EIaYzZALUWVfppZ7Y5MXb70vtNM4b2D3"
    private let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 15_8 like Mac OS X)"
    private let desktopUserAgent = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36"

    private var clientID: String {
        if let saved = UserDefaults.standard.string(forKey: "client_id"), saved.count == 32 {
            return saved
        }
        return fallbackClientID
    }

    private let tracksLock = NSLock()
    private var tracksTasks: [Int: Task<[Track], Error>] = [:]

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.httpAdditionalHeaders = ["User-Agent": userAgent]
        return URLSession(configuration: config)
    }()

    /// Desktop session for the public site: the mobile user agent gets
    /// redirected to m.soundcloud.com, which has no JS bundle with client_id.
    private lazy var webSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.httpAdditionalHeaders = ["User-Agent": desktopUserAgent]
        return URLSession(configuration: config)
    }()

    private func request(_ url: URL) async throws -> Data {
        let (data, response) = try await session.data(from: url)
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            throw APIError.http(http.statusCode)
        }
        return data
    }

    func search(_ query: String) async throws -> [Track] {
        try await search(query, limit: 10)
    }

    func search(_ query: String, limit: Int) async throws -> [Track] {
        do {
            return try await search(query, clientID: clientID, limit: limit)
        } catch {
            if Task.isCancelled { throw error }
            Log.write("search failed: \(error.localizedDescription)")
            if let fresh = try? await refreshClientID() {
                do {
                    return try await search(query, clientID: fresh, limit: limit)
                } catch {
                    Log.write("search with fresh id failed: \(error.localizedDescription)")
                    throw error
                }
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
            return try await search(query, clientID: clientID, limit: limit)
        }
    }

    private func search(_ query: String, clientID: String, limit: Int) async throws -> [Track] {
        var comps = URLComponents(string: "https://api-v2.soundcloud.com/search/tracks")!
        comps.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "limit", value: String(limit))
        ]
        let data = try await request(comps.url!)
        let decoded = try JSONDecoder().decode(SearchResponse.self, from: data)
        return (decoded.collection ?? []).compactMap { map($0) }
    }

    func tracks(ids: [Int]) async throws -> [Track] {
        do {
            return try await tracks(ids: ids, clientID: clientID)
        } catch {
            if Task.isCancelled { throw error }
            if let fresh = try? await refreshClientID() {
                return try await tracks(ids: ids, clientID: fresh)
            }
            throw error
        }
    }

    private func tracks(ids: [Int], clientID: String) async throws -> [Track] {
        var out: [Track] = []
        var start = 0
        while start < ids.count {
            let end = min(start + 50, ids.count)
            let chunk = ids[start..<end].map(String.init).joined(separator: ",")
            var comps = URLComponents(string: "https://api-v2.soundcloud.com/tracks")!
            comps.queryItems = [
                URLQueryItem(name: "ids", value: chunk),
                URLQueryItem(name: "client_id", value: clientID)
            ]
            let data = try await request(comps.url!)
            let decoded = try JSONDecoder().decode([APITrack].self, from: data)
            out += decoded.compactMap { map($0, requireMedia: false) }
            start = end
        }
        return out
    }

    func related(to id: Int, limit: Int = 20) async throws -> [Track] {
        let data = try await ZenCache.shared.data(source: .related, id: id) {
            try await self.relatedData(to: id, limit: limit)
        }
        return try decodeTracks(data)
    }

    private func relatedData(to id: Int, limit: Int) async throws -> Data {
        do {
            return try await relatedData(to: id, limit: limit, clientID: clientID)
        } catch {
            if Task.isCancelled { throw error }
            guard let apiError = error as? APIError,
                  case .http(let code) = apiError,
                  code == 401 || code == 403 else { throw error }
            guard let fresh = try? await refreshClientID() else { throw error }
            return try await relatedData(to: id, limit: limit, clientID: fresh)
        }
    }

    private func relatedData(to id: Int, limit: Int, clientID: String) async throws -> Data {
        var comps = URLComponents(string: "https://api-v2.soundcloud.com/tracks/\(id)/related")!
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "limit", value: String(limit))
        ]
        return try await request(comps.url!)
    }

    func userLikes(id: Int, limit: Int = 20) async throws -> [Track] {
        let data = try await ZenCache.shared.data(source: .likes, id: id) {
            try await self.userLikesData(id: id, limit: limit)
        }
        let decoded = try JSONDecoder().decode(LikesResponse.self, from: data)
        return (decoded.collection ?? []).compactMap { entry -> Track? in
            if let kind = entry.kind, kind != "like" { return nil }
            guard let track = entry.track else { return nil }
            return map(track)
        }
    }

    private func userLikesData(id: Int, limit: Int) async throws -> Data {
        do {
            return try await userLikesData(id: id, limit: limit, clientID: clientID)
        } catch {
            if Task.isCancelled { throw error }
            guard let apiError = error as? APIError,
                  case .http(let code) = apiError,
                  code == 401 || code == 403 else { throw error }
            guard let fresh = try? await refreshClientID() else { throw error }
            return try await userLikesData(id: id, limit: limit, clientID: fresh)
        }
    }

    private func userLikesData(id: Int, limit: Int, clientID: String) async throws -> Data {
        var comps = URLComponents(string: "https://api-v2.soundcloud.com/users/\(id)/likes")!
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "limit", value: String(limit))
        ]
        return try await request(comps.url!)
    }

    static let maxUserTrackPages = 20

    /// Fetches up to `maxPages` pages of raw track payloads, following
    /// `next_href` and keeping already fetched pages when a later page fails.
    static func collectTrackPages(
        maxPages: Int = SoundCloudAPI.maxUserTrackPages,
        fetch: (_ page: Int, _ link: String?) async throws -> Data
    ) async throws -> [APITrack] {
        var out: [APITrack] = []
        var seenIDs: Set<Int> = []
        var visitedLinks: Set<String> = []
        var link: String?
        var page = 0
        while page < maxPages {
            let data: Data
            do {
                data = try await fetch(page, link)
            } catch {
                if page == 0 { throw error }
                break
            }
            let decoded: SearchResponse
            do {
                decoded = try JSONDecoder().decode(SearchResponse.self, from: data)
            } catch {
                if page == 0 { throw error }
                break
            }
            let items = decoded.collection ?? []
            if items.isEmpty { break }
            for item in items {
                guard let id = item.id else { continue }
                if seenIDs.insert(id).inserted {
                    out.append(item)
                }
            }
            guard let next = decoded.next_href,
                  !next.isEmpty,
                  visitedLinks.insert(next).inserted else { break }
            link = next
            page += 1
        }
        return out
    }

    /// Fetches every page of an uploader's tracks, caching each raw page and
    /// coalescing concurrent requests for the same uploader.
    func userTracks(id: Int, limit: Int = 200) async throws -> [Track] {
        let task = inFlightTracksTask(id: id, limit: limit)
        return try await task.value
    }

    private func inFlightTracksTask(id: Int, limit: Int) -> Task<[Track], Error> {
        tracksLock.lock()
        if let existing = tracksTasks[id] {
            tracksLock.unlock()
            return existing
        }
        let task: Task<[Track], Error> = Task { [weak self] in
            guard let self else { throw APIError.unavailable }
            return try await self.fetchUserTracks(id: id, limit: limit)
        }
        tracksTasks[id] = task
        tracksLock.unlock()
        Task { [weak self] in
            _ = try? await task.value
            self?.clearInFlightTracks(id: id)
        }
        return task
    }

    private func clearInFlightTracks(id: Int) {
        tracksLock.lock()
        tracksTasks[id] = nil
        tracksLock.unlock()
    }

    private func fetchUserTracks(id: Int, limit: Int) async throws -> [Track] {
        let items = try await Self.collectTrackPages { page, link in
            try await ZenCache.shared.data(source: .tracks, id: id, page: page) {
                if let link {
                    return try await self.userTracksPageData(link)
                }
                return try await self.userTracksData(id: id, limit: limit)
            }
        }
        return items.compactMap { map($0) }
    }

    private func userTracksData(id: Int, limit: Int) async throws -> Data {
        do {
            return try await userTracksData(id: id, limit: limit, clientID: clientID)
        } catch {
            if Task.isCancelled { throw error }
            guard let apiError = error as? APIError,
                  case .http(let code) = apiError,
                  code == 401 || code == 403 else { throw error }
            guard let fresh = try? await refreshClientID() else { throw error }
            return try await userTracksData(id: id, limit: limit, clientID: fresh)
        }
    }

    private func userTracksData(id: Int, limit: Int, clientID: String) async throws -> Data {
        var comps = URLComponents(string: "https://api-v2.soundcloud.com/users/\(id)/tracks")!
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "limit", value: String(limit))
        ]
        return try await request(comps.url!)
    }

    private func userTracksPageData(_ link: String) async throws -> Data {
        do {
            return try await userTracksPageData(link, clientID: clientID)
        } catch {
            if Task.isCancelled { throw error }
            guard let apiError = error as? APIError,
                  case .http(let code) = apiError,
                  code == 401 || code == 403 else { throw error }
            guard let fresh = try? await refreshClientID() else { throw error }
            return try await userTracksPageData(link, clientID: fresh)
        }
    }

    private func userTracksPageData(_ link: String, clientID: String) async throws -> Data {
        guard var comps = URLComponents(string: link) else { throw APIError.unavailable }
        var items = (comps.queryItems ?? []).filter { $0.name != "client_id" }
        items.append(URLQueryItem(name: "client_id", value: clientID))
        comps.queryItems = items
        guard let url = comps.url else { throw APIError.unavailable }
        return try await request(url)
    }

    private func decodeTracks(_ data: Data) throws -> [Track] {
        let decoded = try JSONDecoder().decode(SearchResponse.self, from: data)
        return (decoded.collection ?? []).compactMap { map($0) }
    }

    private func map(_ item: APITrack, requireMedia: Bool = true) -> Track? {
        guard let id = item.id else { return nil }
        let media = (item.media?.transcodings ?? []).compactMap { t -> Transcoding? in
            guard let url = t.url else { return nil }
            let proto = t.format?.proto ?? ""
            if proto.contains("encrypted") { return nil }
            return Transcoding(url: url, preset: t.preset ?? "", proto: proto)
        }
        if requireMedia && media.isEmpty { return nil }
        let title = item.title ?? "untitled"
        let artist = item.user?.username ?? "unknown"
        let publisher = clean(item.publisher_metadata?.artist)
        let artistKey = publisher ?? artistFromTitle(title) ?? artist
        return Track(
            id: id,
            title: title,
            artist: artist,
            artistKey: artistKey,
            duration: Int(((item.duration ?? 0) / 1000).rounded()),
            permalink: item.permalink_url ?? "",
            artwork: item.artwork_url.map(bigArtwork),
            genre: item.genre ?? "",
            tags: item.tag_list ?? "",
            media: media,
            authorization: item.track_authorization ?? "",
            uploaderID: item.user?.id
        )
    }

    private func clean(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }

    private func artistFromTitle(_ title: String) -> String? {
        for separator in [" - ", " – ", " — "] {
            guard let range = title.range(of: separator) else { continue }
            let artist = String(title[..<range.lowerBound])
                .trimmingCharacters(in: .whitespaces)
            if artist.count >= 2 && artist.count <= 40 { return artist }
        }
        return nil
    }

    private func bigArtwork(_ url: String) -> String {
        url.replacingOccurrences(of: "-large.", with: "-t500x500.")
    }

    func track(id: Int) async throws -> Track {
        do {
            return try await track(id: id, clientID: clientID)
        } catch {
            if Task.isCancelled { throw error }
            Log.write("track \(id) failed: \(error.localizedDescription)")
            guard let apiError = error as? APIError,
                  case .http(let code) = apiError,
                  code == 401 || code == 403 else { throw error }
            guard let fresh = try? await refreshClientID() else { throw error }
            return try await track(id: id, clientID: fresh)
        }
    }

    private func track(id: Int, clientID: String) async throws -> Track {
        var comps = URLComponents(string: "https://api-v2.soundcloud.com/tracks/\(id)")!
        comps.queryItems = [URLQueryItem(name: "client_id", value: clientID)]
        let data = try await request(comps.url!)
        let decoded = try JSONDecoder().decode(APITrack.self, from: data)
        guard let track = map(decoded) else { throw APIError.unavailable }
        return track
    }

    private func ordered(_ media: [Transcoding]) -> [Transcoding] {
        var result: [Transcoding] = []
        for preset in ["aac_160k", "abr_sq", "aac_96k"] {
            result += media.filter { $0.preset == preset && !result.contains($0) }
        }
        result += media.filter { candidate in !result.contains(candidate) }
        return result
    }

    func streamURL(for track: Track) async throws -> URL {
        guard !track.media.isEmpty else { throw APIError.unavailable }
        do {
            return try await streamURL(for: track, clientID: clientID)
        } catch {
            if Task.isCancelled { throw error }
            Log.write("stream \(track.id) failed: \(error.localizedDescription)")
            guard let apiError = error as? APIError,
                  case .http(let code) = apiError,
                  code == 401 || code == 403 else { throw error }
            guard let fresh = try? await refreshClientID() else { throw error }
            return try await streamURL(for: track, clientID: fresh)
        }
    }

    private func streamURL(for track: Track, clientID: String) async throws -> URL {
        Log.write("resolve \(track.id) media=\(track.media.count)")
        var lastError: Error = APIError.unavailable
        for transcoding in ordered(track.media) {
            do {
                var comps = URLComponents(string: transcoding.url)!
                comps.queryItems = [
                    URLQueryItem(name: "client_id", value: clientID),
                    URLQueryItem(name: "track_authorization", value: track.authorization)
                ]
                let data = try await request(comps.url!)
                struct Stream: Decodable { let url: String }
                let stream = try JSONDecoder().decode(Stream.self, from: data)
                guard let url = URL(string: stream.url) else { throw APIError.unavailable }
                return url
            } catch {
                lastError = error
                Log.write("transcoding \(transcoding.preset) failed: \(error.localizedDescription)")
            }
        }
        throw lastError
    }

    func refreshClientID() async throws -> String {
        guard let home = URL(string: "https://soundcloud.com/") else {
            throw APIError.noClientID
        }
        let (data, response) = try await webSession.data(from: home)
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            throw APIError.http(http.statusCode)
        }
        let text = String(decoding: data, as: UTF8.self)
        let assets = matches(in: text, pattern: #"https://a-v2\.sndcdn\.com/assets/[A-Za-z0-9\-_]+\.js"#)
        // The client id lives in the big application bundle, which is usually
        // the last script on the page. Try the newest/last assets first.
        for asset in assets.reversed().prefix(12) {
            guard let url = URL(string: asset),
                  let (jsData, _) = try? await webSession.data(from: url) else { continue }
            let js = String(decoding: jsData, as: UTF8.self)
            let patterns = [
                #"client_id:\s*"([a-zA-Z0-9]{32})""#,
                #"client_id=([a-zA-Z0-9]{32})"#
            ]
            for pattern in patterns {
                if let id = matches(in: js, pattern: pattern).first {
                    UserDefaults.standard.set(id, forKey: "client_id")
                    Log.write("client id refreshed")
                    return id
                }
            }
        }
        Log.write("client id refresh failed, assets=\(assets.count)")
        throw APIError.noClientID
    }

    private func matches(in text: String, pattern: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            let group = match.numberOfRanges > 1 ? 1 : 0
            guard let r = Range(match.range(at: group), in: text) else { return nil }
            return String(text[r])
        }
    }
}

enum APIError: LocalizedError {
    case http(Int)
    case unavailable
    case noClientID

    var errorDescription: String? {
        switch self {
        case .http(let code): return "HTTP \(code)"
        case .unavailable: return "TRACK UNAVAILABLE"
        case .noClientID: return "NO CLIENT ID"
        }
    }
}
