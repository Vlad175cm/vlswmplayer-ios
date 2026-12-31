import XCTest
@testable import VLSWMPlayer

final class ZenRecentTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testSaveAndLoadTrimToWindowLimits() {
        let url = dir.appendingPathComponent("zen_recent.json")
        let recent = ZenRecentFile(
            tracks: Array(0..<120),
            artists: (0..<15).map { "Artist \($0)" }
        )
        XCTAssertTrue(ZenRecentStore.save(recent, to: url))
        let loaded = ZenRecentStore.load(from: url)
        XCTAssertEqual(loaded.tracks.count, 100)
        XCTAssertEqual(loaded.tracks.first, 20)
        XCTAssertEqual(loaded.tracks.last, 119)
        XCTAssertEqual(loaded.artists.count, 10)
        XCTAssertEqual(loaded.artists.first, "artist 5")
        XCTAssertEqual(loaded.artists.last, "artist 14")
    }

    func testLoadMissingOrCorruptFileIsEmpty() throws {
        let missing = dir.appendingPathComponent("missing.json")
        XCTAssertEqual(ZenRecentStore.load(from: missing), ZenRecentFile(tracks: [], artists: []))
        let corrupt = dir.appendingPathComponent("corrupt.json")
        try Data("not json".utf8).write(to: corrupt)
        XCTAssertEqual(ZenRecentStore.load(from: corrupt), ZenRecentFile(tracks: [], artists: []))
    }

    func testRemoveLegacyDeletesOldHistoryAndKeepsOtherFiles() throws {
        for name in ["zen_history.json", "uploaded", "uploaded.json", "artwork", "likes.json"] {
            try Data("x".utf8).write(to: dir.appendingPathComponent(name))
        }
        ZenRecentStore.removeLegacy(in: dir)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(remaining, ["likes.json"])
    }
}
