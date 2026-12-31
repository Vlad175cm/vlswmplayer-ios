import XCTest
@testable import VLSWMPlayer

final class PaginationTests: XCTestCase {
    func testFollowsNextHrefAndDeduplicatesTracks() async throws {
        var calls: [(Int, String?)] = []
        let items = try await SoundCloudAPI.collectTrackPages { page, link in
            calls.append((page, link))
            if page == 0 {
                return Data(
                    #"{"collection":[{"id":1},{"id":2}],"next_href":"https://api/next?cursor=2"}"#
                        .utf8
                )
            }
            return Data(#"{"collection":[{"id":2},{"id":3}]}"#.utf8)
        }
        XCTAssertEqual(items.compactMap(\.id), [1, 2, 3])
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls[0].0, 0)
        XCTAssertNil(calls[0].1)
        XCTAssertEqual(calls[1].0, 1)
        XCTAssertEqual(calls[1].1, "https://api/next?cursor=2")
    }

    func testMalformedLaterPageKeepsEarlierPages() async throws {
        let items = try await SoundCloudAPI.collectTrackPages { page, _ in
            if page == 0 {
                return Data(
                    #"{"collection":[{"id":1}],"next_href":"https://api/next?cursor=2"}"#
                        .utf8
                )
            }
            return Data("not json".utf8)
        }
        XCTAssertEqual(items.compactMap(\.id), [1])
    }

    func testFailedLaterPageKeepsEarlierPages() async throws {
        struct PageError: Error {}
        let items = try await SoundCloudAPI.collectTrackPages { page, _ in
            if page == 0 {
                return Data(
                    #"{"collection":[{"id":1}],"next_href":"https://api/next?cursor=2"}"#
                        .utf8
                )
            }
            throw PageError()
        }
        XCTAssertEqual(items.compactMap(\.id), [1])
    }

    func testMalformedFirstPageThrows() async {
        do {
            _ = try await SoundCloudAPI.collectTrackPages { _, _ in
                Data("not json".utf8)
            }
            XCTFail("expected decoding error")
        } catch {
            XCTAssertTrue(error is DecodingError)
        }
    }

    func testStopsAtTwentyPageCap() async throws {
        var calls = 0
        let items = try await SoundCloudAPI.collectTrackPages { page, _ in
            calls += 1
            let json = """
            {"collection":[{"id":\(page + 1)}],"next_href":"https://api/next?page=\(page + 1)"}
            """
            return Data(json.utf8)
        }
        XCTAssertEqual(SoundCloudAPI.maxUserTrackPages, 20)
        XCTAssertEqual(calls, 20)
        XCTAssertEqual(items.compactMap(\.id), Array(1...20))
    }

    func testRepeatedNextHrefStopsPagination() async throws {
        var calls = 0
        let items = try await SoundCloudAPI.collectTrackPages { _, _ in
            calls += 1
            return Data(
                #"{"collection":[{"id":1}],"next_href":"https://api/same"}"#.utf8
            )
        }
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(items.compactMap(\.id), [1])
    }
}
