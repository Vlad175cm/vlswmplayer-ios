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

    var track: Track {
        Track(
            id: id,
            title: title,
            artist: artist,
            artistKey: artist,
            duration: duration,
            permalink: permalink,
            artwork: artwork,
            genre: genre ?? "",
            tags: tags ?? "",
            media: [],
            authorization: ""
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
        tags: String? = nil
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.duration = duration
        self.permalink = permalink
        self.artwork = artwork
        self.genre = genre
        self.tags = tags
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
    }
}

private struct APIUser: Decodable {
    let username: String?
}

private struct APIMedia: Decodable {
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

private struct APITrack: Decodable {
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

private struct APIPublisher: Decodable {
    let artist: String?
}

private struct SearchResponse: Decodable {
    let collection: [APITrack]?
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
        do {
            return try await related(to: id, limit: limit, clientID: clientID)
        } catch {
            if Task.isCancelled { throw error }
            if let fresh = try? await refreshClientID() {
                return try await related(to: id, limit: limit, clientID: fresh)
            }
            throw error
        }
    }

    private func related(to id: Int, limit: Int, clientID: String) async throws -> [Track] {
        var comps = URLComponents(string: "https://api-v2.soundcloud.com/tracks/\(id)/related")!
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "limit", value: String(limit))
        ]
        let data = try await request(comps.url!)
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
            authorization: item.track_authorization ?? ""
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
