import XCTest
@testable import VLSWMPlayer

final class ZenCacheTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testFreshCacheSkipsNetworkAndPersistsRawBody() async throws {
        let cache = ZenCache(directory: dir, ttl: 3600)
        let body = Data(#"{"collection":[]}"#.utf8)
        let first = try await cache.data(source: .related, id: 7) {
            body
        }
        XCTAssertEqual(first, body)

        let file = dir.appendingPathComponent("related-7.json")
        let stored = try Data(contentsOf: file)
        XCTAssertEqual(stored, body)

        let second = try await cache.data(source: .related, id: 7) {
            XCTFail("fresh memory entry must not hit the network")
            return Data()
        }
        XCTAssertEqual(second, body)

        let freshInstance = ZenCache(directory: dir, ttl: 3600)
        let third = try await freshInstance.data(source: .related, id: 7) {
            XCTFail("fresh disk entry must not hit the network")
            return Data()
        }
        XCTAssertEqual(third, body)
    }

    func testStaleFallbackReturnsDiskBodyOnFailure() async throws {
        let cache = ZenCache(directory: dir, ttl: 0)
        let body = Data(#"{"collection":[1]}"#.utf8)
        _ = try await cache.data(source: .likes, id: 42) {
            body
        }
        let fallback = try await cache.data(source: .likes, id: 42) {
            throw URLError(.notConnectedToInternet)
        }
        XCTAssertEqual(fallback, body)
    }

    func testFailureWithoutCacheThrows() async {
        let cache = ZenCache(directory: dir, ttl: 3600)
        do {
            _ = try await cache.data(source: .tracks, id: 5) {
                throw URLError(.notConnectedToInternet)
            }
            XCTFail("expected error")
        } catch {
            XCTAssertTrue(error is URLError)
        }
    }

    func testPagesUseSeparateCacheEntries() async throws {
        let cache = ZenCache(directory: dir, ttl: 3600)
        let first = try await cache.data(source: .tracks, id: 9) {
            Data("page0".utf8)
        }
        let second = try await cache.data(source: .tracks, id: 9, page: 1) {
            Data("page1".utf8)
        }
        XCTAssertEqual(first, Data("page0".utf8))
        XCTAssertEqual(second, Data("page1".utf8))
        let zero = try Data(contentsOf: dir.appendingPathComponent("tracks-9.json"))
        let one = try Data(contentsOf: dir.appendingPathComponent("tracks-9-p1.json"))
        XCTAssertEqual(zero, first)
        XCTAssertEqual(one, second)
    }

    func testInitPrunesExpiredEntries() throws {
        let oldFile = dir.appendingPathComponent("related-1.json")
        let freshFile = dir.appendingPathComponent("related-2.json")
        try Data("old".utf8).write(to: oldFile)
        try Data("fresh".utf8).write(to: freshFile)
        let oldDate = Date().addingTimeInterval(-3 * 24 * 60 * 60)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: oldFile.path)

        _ = ZenCache(directory: dir, ttl: 3600)

        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(Set(files), Set(["related-2.json"]))
    }

    func testInitBoundsCacheToNewestEntries() throws {
        let count = ZenCache.maxEntries + 5
        let base = Date().addingTimeInterval(-5000)
        for index in 0..<count {
            let file = dir.appendingPathComponent("related-\(index).json")
            try Data("{}".utf8).write(to: file)
            try FileManager.default.setAttributes(
                [.modificationDate: base.addingTimeInterval(Double(index))],
                ofItemAtPath: file.path
            )
        }

        _ = ZenCache(directory: dir, ttl: 7 * 24 * 60 * 60)

        let files = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
        XCTAssertEqual(files.count, ZenCache.maxEntries)
        XCTAssertFalse(files.contains("related-0.json"))
        XCTAssertFalse(files.contains("related-4.json"))
        XCTAssertTrue(files.contains("related-5.json"))
        XCTAssertTrue(files.contains("related-\(count - 1).json"))
    }

    func testClearRemovesMemoryAndDisk() async throws {
        let cache = ZenCache(directory: dir, ttl: 3600)
        _ = try await cache.data(source: .tracks, id: 5) {
            Data("old".utf8)
        }
        cache.clear()
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertTrue(files.isEmpty)
        let fresh = try await cache.data(source: .tracks, id: 5) {
            Data("new".utf8)
        }
        XCTAssertEqual(fresh, Data("new".utf8))
    }
}
