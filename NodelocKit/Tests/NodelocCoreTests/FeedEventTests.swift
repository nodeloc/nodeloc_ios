import Foundation
import XCTest
@testable import NodelocCore

/// What a topic list tells the server about what the reader saw and opened.
final class FeedEventTests: XCTestCase {
    func testARowIsSeenOncePerLoadAndEveryOpeningCounts() {
        var log = FeedEventLog()
        log.seen(list: "hot", topicID: 7, position: 0)
        log.seen(list: "hot", topicID: 8, position: 1)
        // Scrolled away and back.
        log.seen(list: "hot", topicID: 7, position: 0)
        log.opened(list: "hot", topicID: 8, position: 1)
        log.opened(list: "hot", topicID: 8, position: 1)
        let batches = log.drain()
        XCTAssertEqual(batches.count, 1)
        XCTAssertEqual(batches.first?.list, "hot")
        XCTAssertEqual(batches.first?.events, [
            FeedEvent(topicID: 7, kind: .impression, position: 0),
            FeedEvent(topicID: 8, kind: .impression, position: 1),
            FeedEvent(topicID: 8, kind: .click, position: 1),
            FeedEvent(topicID: 8, kind: .click, position: 1),
        ])
        // Nothing is sent twice, and a row already seen stays seen.
        XCTAssertTrue(log.isEmpty)
        log.seen(list: "hot", topicID: 7, position: 0)
        XCTAssertTrue(log.drain().isEmpty)
    }

    func testListsAreKeptApartAndAReloadCountsAgain() {
        var log = FeedEventLog()
        log.seen(list: "hot", topicID: 7, position: 0)
        // The same topic in another list is another sighting.
        log.seen(list: "personalized", topicID: 7, position: 3)
        XCTAssertEqual(log.drain().map(\.list), ["hot", "personalized"])

        log.reloaded(list: "hot")
        log.seen(list: "hot", topicID: 7, position: 0)
        log.seen(list: "personalized", topicID: 7, position: 3)
        let again = log.drain()
        XCTAssertEqual(again.map(\.list), ["hot"])
        XCTAssertEqual(again.first?.events, [FeedEvent(topicID: 7, kind: .impression, position: 0)])
    }

    func testListsOfOneNameAreSeenApartAndSentTogether() {
        var log = FeedEventLog()
        // Two tag pages are both `tag` to the server, and the same topic can
        // stand in each: seen once per page, not once for both.
        log.seen(list: "tag", scope: "swift", topicID: 7, position: 0)
        log.seen(list: "tag", scope: "ios", topicID: 7, position: 4)
        log.seen(list: "tag", scope: "swift", topicID: 7, position: 0)
        // The scope is bookkeeping only: one request for the one list.
        let batches = log.drain()
        XCTAssertEqual(batches.map(\.list), ["tag"])
        XCTAssertEqual(batches.first?.events, [
            FeedEvent(topicID: 7, kind: .impression, position: 0),
            FeedEvent(topicID: 7, kind: .impression, position: 4),
        ])
    }

    func testAReloadCountsAgainOnlyForTheListThatReloaded() {
        var log = FeedEventLog()
        log.seen(list: "tag", scope: "swift", topicID: 7, position: 0)
        log.seen(list: "tag", scope: "ios", topicID: 7, position: 4)
        // Another list altogether that happens to carry the same scope.
        log.seen(list: "node", scope: "swift", topicID: 7, position: 2)
        // A list with no scope is its own list too.
        log.seen(list: "tag", topicID: 7, position: 9)
        _ = log.drain()

        log.reloaded(list: "tag", scope: "swift")
        log.seen(list: "tag", scope: "swift", topicID: 7, position: 1)
        log.seen(list: "tag", scope: "ios", topicID: 7, position: 4)
        log.seen(list: "node", scope: "swift", topicID: 7, position: 2)
        log.seen(list: "tag", topicID: 7, position: 9)
        let again = log.drain()
        XCTAssertEqual(again.map(\.list), ["tag"])
        XCTAssertEqual(again.first?.events, [FeedEvent(topicID: 7, kind: .impression, position: 1)])
    }

    func testALongScrollGoesOutInRequestsTheServerAccepts() {
        var log = FeedEventLog()
        for index in 0..<250 { log.seen(list: "latest", topicID: index + 1, position: index) }
        // A row the list no longer holds has no position to report.
        log.seen(list: "latest", topicID: 999, position: -1)
        log.opened(list: "latest", topicID: 999, position: -1)
        let batches = log.drain()
        XCTAssertEqual(batches.map(\.events.count), [100, 100, 50])
        XCTAssertEqual(batches.last?.events.last?.position, 249)
    }

    func testAnEventIsSentInTheServersWords() {
        let json = FeedEvent(topicID: 42, kind: .click, position: 3).json
        XCTAssertEqual(json["topic_id"] as? Int, 42)
        XCTAssertEqual(json["kind"] as? String, "click")
        XCTAssertEqual(json["position"] as? Int, 3)
        XCTAssertEqual(FeedEvent.Kind.impression.rawValue, "impression")
    }
}
