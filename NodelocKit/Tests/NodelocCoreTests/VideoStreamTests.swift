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

    func testStreamCarriesThePosterWhenThereIsOne() throws {
        let json = """
        {"videos":[
          {"id":1,"video":{"provider":"upload","poster_url":"https://x/video/aa/poster.jpg","width":720}},
          {"id":2,"video":{"provider":"upload","poster_url":null}},
          {"id":3}
        ]}
        """
        let page = try NodelocJSON.decode(NLVideoList.self, from: Data(json.utf8))
        XCTAssertEqual(page.videos.map { $0.video?.posterUrl }, ["https://x/video/aa/poster.jpg", nil, nil])
        let shaped: VideoSuggestionsResponse = try DiscourseClient.shaped([
            "topics": [["id": 1, "title": "", "image_url": "https://x/video/aa/poster.jpg"]],
        ])
        XCTAssertEqual(shaped.topics?.first?.imageUrl, "https://x/video/aa/poster.jpg")
    }

    @MainActor
    func testStreamShapesIntoSuggestions() throws {
        let response: VideoSuggestionsResponse = try DiscourseClient.shaped([
            "topics": [["id": 121810, "title": "竖着拍的"], ["id": 121738, "title": ""]],
        ])
        XCTAssertEqual(response.topics?.map(\.id), [121810, 121738])
    }

    func testSeenGoesToTheServerOldestFirst() {
        XCTAssertTrue(VideoSeen.query([]).isEmpty)
        XCTAssertEqual(VideoSeen.query([7, 3, 9]), [URLQueryItem(name: "seen", value: "7,3,9")])
        // The server reads the end of a long list, so that is the part sent.
        let long = VideoSeen.query(Array(1...100)).first?.value?.split(separator: ",") ?? []
        XCTAssertEqual(long.count, 60)
        XCTAssertEqual(long.first, "41")
        XCTAssertEqual(long.last, "100")
    }

    func testWatchMeterCountsOnlyUninterruptedPlayback() {
        var meter = VideoWatchMeter()
        // Waiting for the first frame.
        meter.tick(at: 10.0, playing: false)
        meter.tick(at: 10.2, playing: false)
        XCTAssertEqual(meter.played, 0)
        // Half a second of playback: the first tick only starts the clock.
        meter.tick(at: 10.4, playing: true)
        meter.tick(at: 10.6, playing: true)
        meter.tick(at: 10.9, playing: true)
        XCTAssertEqual(meter.played, 0.5, accuracy: 0.001)
        // Paused: the observer goes quiet, and the tick that ends the silence
        // is not ten seconds of watching.
        meter.tick(at: 20.9, playing: true)
        meter.tick(at: 21.1, playing: true)
        XCTAssertEqual(meter.played, 0.7, accuracy: 0.001)
        // A tick while paused stops the clock until playback resumes.
        meter.tick(at: 21.3, playing: false)
        meter.tick(at: 21.5, playing: true)
        XCTAssertEqual(meter.played, 0.7, accuracy: 0.001)
    }
}
