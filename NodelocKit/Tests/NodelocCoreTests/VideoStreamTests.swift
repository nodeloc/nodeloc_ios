import Foundation
import XCTest
@testable import NodelocCore

/// The swipe queue reads only the topic ids out of the video stream; every
/// other field of the list item, and the `video` object, must be skipped.
final class VideoStreamTests: XCTestCase {
    func testStreamPageDecodesToItsTopicsInOrder() throws {
        let json = """
        {"videos":[
          {"id":121810,"title":"竖着拍的","node_slug":"music","author":"evan","reply_count":2,"vote_score":5,
           "first_post_id":1103900,"viewer_vote":0,"card_media":{"images":[],"video":{"provider":"upload"}},
           "video":{"provider":"upload","id":"aa","url":"https://x/video/aa/master.m3u8","hls_url":"https://x/video/aa/master.m3u8",
                    "poster_url":null,"width":720,"height":1280,"duration":31}},
          {"id":121738,"title":null}
        ],"next_cursor":null}
        """
        let page = try NodelocJSON.decode(NLVideoList.self, from: Data(json.utf8))
        XCTAssertEqual(page.videos.map(\.id), [121810, 121738])
        XCTAssertEqual(page.videos.first?.title, "竖着拍的")
        XCTAssertNil(page.videos.last?.title)
    }

    @MainActor
    func testStreamShapesIntoSuggestions() throws {
        let response: VideoSuggestionsResponse = try DiscourseClient.shaped([
            "topics": [["id": 121810, "title": "竖着拍的"], ["id": 121738, "title": ""]],
        ])
        XCTAssertEqual(response.topics?.map(\.id), [121810, 121738])
    }
}
