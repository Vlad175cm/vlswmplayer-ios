import Foundation

enum ZenCacheSource: String {
    case related
    case likes
    case tracks
}

/// Disk + memory cache for SoundCloud graph responses. Every entry stores the
/// raw JSON body for 24 hours; an expired entry is still used when the network
/// request fails.
final class ZenCache {
    static let shared = ZenCache()
    static let maxEntries = 256

    let dir: URL
    let ttl: TimeInterval
    private let retention: TimeInterval
    private let lock = NSLock()
    private var memory: [String: (data: Data, date: Date)] = [:]
    private var writesSinceMaintenance = 0

    init(directory: URL? = nil, ttl: TimeInterval = 24 * 60 * 60) {
        if let directory {
            dir = directory
        } else {
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            dir = base.appendingPathComponent("vlswmplayer-zen", isDirectory: true)
        }
        self.ttl = ttl
        retention = max(ttl * 2, 60 * 60)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        prune()
    }

    static func key(source: ZenCacheSource, id: Int, page: Int = 0) -> String {
        page == 0 ? "\(source.rawValue)-\(id)" : "\(source.rawValue)-\(id)-p\(page)"
    }

    func data(
        source: ZenCacheSource,
        id: Int,
        page: Int = 0,
        fetch: () async throws -> Data
    ) async throws -> Data {
        let key = Self.key(source: source, id: id, page: page)
        let cachedMemory = memoryEntry(key)
        if let cachedMemory, Date().timeIntervalSince(cachedMemory.date) < ttl {
            return cachedMemory.data
        }

        let file = dir.appendingPathComponent("\(key).json")
        let cachedDisk = diskEntry(file)
        if let cachedDisk, Date().timeIntervalSince(cachedDisk.date) < ttl {
            storeMemory(key, data: cachedDisk.data, date: cachedDisk.date)
            return cachedDisk.data
        }

        do {
            let fresh = try await fetch()
            let now = Date()
            storeMemory(key, data: fresh, date: now)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if (try? fresh.write(to: file, options: .atomic)) != nil {
                noteWrite()
            }
            return fresh
        } catch {
            if let cachedDisk { return cachedDisk.data }
            if let cachedMemory { return cachedMemory.data }
            throw error
        }
    }

    func clear() {
        lock.lock()
        memory.removeAll()
        writesSinceMaintenance = 0
        lock.unlock()
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for file in files {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func noteWrite() {
        lock.lock()
        writesSinceMaintenance += 1
        let runMaintenance = writesSinceMaintenance >= 32
        if runMaintenance { writesSinceMaintenance = 0 }
        lock.unlock()
        if runMaintenance { prune() }
    }

    /// Drops entries past the stale-retention window and keeps the directory
    /// bounded to the newest `maxEntries` files.
    private func prune() {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        let now = Date()
        var kept: [(url: URL, date: Date)] = []
        for file in files where file.pathExtension == "json" {
            let values = try? file.resourceValues(forKeys: [.contentModificationDateKey])
            let date = values?.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(date) > retention {
                try? fm.removeItem(at: file)
            } else {
                kept.append((file, date))
            }
        }
        if kept.count > Self.maxEntries {
            kept.sort { $0.date < $1.date }
            for entry in kept.prefix(kept.count - Self.maxEntries) {
                try? fm.removeItem(at: entry.url)
            }
        }
        lock.lock()
        let cutoff = now.addingTimeInterval(-retention)
        memory = memory.filter { $0.value.date >= cutoff }
        lock.unlock()
    }

    private func memoryEntry(_ key: String) -> (data: Data, date: Date)? {
        lock.lock()
        defer { lock.unlock() }
        return memory[key]
    }

    private func storeMemory(_ key: String, data: Data, date: Date) {
        lock.lock()
        memory[key] = (data: data, date: date)
        lock.unlock()
    }

    private func diskEntry(_ file: URL) -> (data: Data, date: Date)? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        let values = try? file.resourceValues(forKeys: [.contentModificationDateKey])
        let date = values?.contentModificationDate ?? .distantPast
        return (data, date)
    }
}
