import XCTest
@testable import VLSWMPlayer

final class LikesTransferTests: XCTestCase {
    func testRoundTripKeepsGenreAndTags() {
        let items = [
            StoredTrack(
                id: 1,
                title: "A",
                artist: "B",
                duration: 10,
                permalink: "https://soundcloud.com/a",
                artwork: "https://x/y.png",
                genre: "Ambient",
                tags: "chill",
                uploaderID: 42,
                artistKey: "Ambient Artist"
            ),
            StoredTrack(
                id: 2,
                title: "C",
                artist: "D",
                duration: 20,
                permalink: "https://soundcloud.com/c",
                artwork: nil,
                genre: nil,
                tags: nil
            )
        ]
        let decoded = LikesTransfer.decode(LikesTransfer.encode(items))
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded[0].id, 1)
        XCTAssertEqual(decoded[0].genre ?? "", "Ambient")
        XCTAssertEqual(decoded[0].tags ?? "", "chill")
        XCTAssertEqual(decoded[0].uploaderID, 42)
        XCTAssertEqual(decoded[0].artistKey, "Ambient Artist")
        XCTAssertEqual(decoded[0].track.artistKey, "Ambient Artist")
        XCTAssertEqual(decoded[1].genre ?? "", "")
        XCTAssertEqual(decoded[1].tags ?? "", "")
        XCTAssertNil(decoded[1].uploaderID)
        XCTAssertNil(decoded[1].artistKey)
        XCTAssertEqual(decoded[1].track.artistKey, "D")
    }

    func testDecodeOldJSONWithoutGenre() {
        let json = #"{"tracks":[{"id":"7","title":"x","artist":"y","duration":1}]}"#
        let decoded = LikesTransfer.decode(Data(json.utf8))
        XCTAssertEqual(decoded.map(\.id), [7])
        XCTAssertNil(decoded[0].genre)
        XCTAssertNil(decoded[0].uploaderID)
        XCTAssertNil(decoded[0].artistKey)
        XCTAssertEqual(decoded[0].track.genre, "")
        XCTAssertEqual(decoded[0].track.artistKey, "y")
    }

    func testDecodeStringUploaderID() {
        let json = #"{"tracks":[{"id":"7","title":"x","uploader_id":"123"}]}"#
        let decoded = LikesTransfer.decode(Data(json.utf8))
        XCTAssertEqual(decoded[0].uploaderID, 123)
    }

    func testExportKeepsStringFieldsForLinuxCompatibility() throws {
        let track = StoredTrack(
            id: 1,
            title: "A",
            artist: "B",
            duration: 10,
            permalink: "https://soundcloud.com/a",
            artwork: nil,
            genre: nil,
            tags: nil,
            uploaderID: 42,
            artistKey: "Producer"
        )
        let data = LikesTransfer.encode([track])
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let tracks = try XCTUnwrap(root["tracks"] as? [[String: Any]])
        XCTAssertEqual(tracks.first?["id"] as? String, "1")
        XCTAssertEqual(tracks.first?["uploader_id"] as? String, "42")
        XCTAssertEqual(tracks.first?["artist_key"] as? String, "Producer")
    }

    func testDecodeAcceptsNumberAndStringIDs() {
        let json = #"{"tracks":[{"id":7,"title":"x"},{"id":"8","title":"y"}]}"#
        let decoded = LikesTransfer.decode(Data(json.utf8))
        XCTAssertEqual(decoded.map(\.id), [7, 8])
    }

    func testDecodeGarbageIsEmpty() {
        XCTAssertTrue(LikesTransfer.decode(Data("nope".utf8)).isEmpty)
    }

    func testStoredTrackDecodesOldLikesFileWithoutUploaderID() throws {
        let json = #"[{"id":1,"title":"t","artist":"a","duration":10,"permalink":"p","genre":"g","tags":"t"}]"#
        let decoded = try JSONDecoder().decode([StoredTrack].self, from: Data(json.utf8))
        XCTAssertEqual(decoded.count, 1)
        XCTAssertNil(decoded[0].uploaderID)
        XCTAssertNil(decoded[0].artistKey)
    }
}
