import Foundation

struct ZenRecentFile: Codable, Equatable {
    var tracks: [Int]
    var artists: [String]
}

/// Loads and saves `zen_recent.json`, keeping the 100-track and 10-artist
/// windows, and removes legacy files from earlier versions.
enum ZenRecentStore {
    static func load(from url: URL) -> ZenRecentFile {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(ZenRecentFile.self, from: data) else {
            return ZenRecentFile(tracks: [], artists: [])
        }
        return trim(decoded)
    }

    @discardableResult
    static func save(_ recent: ZenRecentFile, to url: URL) -> Bool {
        let trimmed = trim(recent)
        guard let data = try? JSONEncoder().encode(trimmed) else { return false }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    static func trim(_ recent: ZenRecentFile) -> ZenRecentFile {
        var tracks: [Int] = []
        var trackSet: Set<Int> = []
        for id in recent.tracks {
            if trackSet.insert(id).inserted {
                tracks.append(id)
            }
        }
        if tracks.count > ZenState.recentTrackLimit {
            tracks.removeFirst(tracks.count - ZenState.recentTrackLimit)
        }

        var artists: [String] = []
        for artist in recent.artists {
            let key = artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty, !artists.contains(key) else { continue }
            artists.append(key)
        }
        if artists.count > ZenState.artistWindow {
            artists.removeFirst(artists.count - ZenState.artistWindow)
        }
        return ZenRecentFile(tracks: tracks, artists: artists)
    }

    static func removeLegacy(in directory: URL) {
        for name in ["uploaded", "uploaded.json", "artwork", "zen_history.json"] {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }
}
