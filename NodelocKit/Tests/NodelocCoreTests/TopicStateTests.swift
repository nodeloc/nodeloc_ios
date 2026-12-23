import Foundation
import XCTest
@testable import NodelocCore

/// What a topic says beyond its replies: status rows, who may reply, who may
/// see or bring back a deleted one, and what the red envelope gave out.
@MainActor
final class TopicStateTests: XCTestCase {
    private typealias Object = [String: Any]

    override func setUp() async throws {
        NodelocAdapterState.shared.reset()
    }

    /// The recorded topic, with `edit` applied to its JSON first.
    private func topic(_ edit: (inout Object) -> Void = { _ in }) throws -> TopicResponse {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: ShapeTests.fixture("topic")) as? Object)
        edit(&json)
        let detail = try NodelocJSON.decode(NLTopicDetail.self, from: JSONSerialization.data(withJSONObject: json))
        return try NodelocJSON.decode(object: DiscourseShape.topicResponse(detail))
    }

    /// Reply 2, deleted by `who`, as read by a manager or by someone else.
    private func deletedReply(by who: String, canModerate: Bool) throws -> TopicPost {
        let response = try topic { json in
            var posts = json["posts"] as? [Object] ?? []
            posts[1]["deleted"] = true
            posts[1]["deleted_by"] = who
            posts[1]["deleted_at"] = "2026-11-25T10:00:00+08:00"
            posts[1]["html"] = ""
            json["posts"] = posts
            json["permissions"] = ["moderate": canModerate, "reply": true]
        }
        return try XCTUnwrap(response.postStream.posts.first { $0.id == 2 })
    }

    func testStatusRowsAreToldApartFromReplies() throws {
        let posts = try topic().postStream.posts
        XCTAssertEqual(posts.first { $0.id == 51 }?.actionCode, "pinned")
        XCTAssertTrue(posts.filter { $0.id != 51 }.allSatisfy { $0.actionCode == nil })
    }

    func testReplyPermissionCarriesThrough() throws {
        XCTAssertEqual(try topic().details?.canReply, true)
        let refused = try topic { $0["permissions"] = ["moderate": false, "reply": false] }
        XCTAssertEqual(refused.details?.canReply, false)
    }

    func testWhoMayViewAndRecoverADeletedReply() throws {
        let removed = try deletedReply(by: "moderator", canModerate: true)
        XCTAssertEqual(removed.canViewDeleted, true)
        XCTAssertEqual(removed.canRecover, true)

        // Its author took it down: a manager reads it but can't bring it back.
        let withdrawn = try deletedReply(by: "author", canModerate: true)
        XCTAssertEqual(withdrawn.canViewDeleted, true)
        XCTAssertEqual(withdrawn.canRecover, false)

        let reader = try deletedReply(by: "moderator", canModerate: false)
        XCTAssertEqual(reader.canViewDeleted, false)
        XCTAssertEqual(reader.canRecover, false)
    }

    func testRedEnvelopeListsItsClaims() throws {
        let json = """
        {"topic_id": 1, "total_points": 10, "total_count": 2, "claimed_count": 2, "remaining_points": 0, "ended": false,
         "claims": [{"username": "alice", "post_id": 2, "points": 7, "created_at": "2026-11-25T10:00:00+08:00"},
                    {"username": "bob", "post_id": 3, "points": 3, "created_at": "2026-11-25T10:01:00+08:00"}]}
        """
        let source = try NodelocJSON.decode(NLRedEnvelope.self, from: Data(json.utf8))
        let envelope: TopicRedEnvelope = try NodelocJSON.decode(object: DiscourseShape.redEnvelope(source))
        XCTAssertEqual(envelope.claims?.map(\.postId), [2, 3])
        XCTAssertEqual(envelope.claims?.map(\.pointsReceived), [7, 3])
        XCTAssertEqual(envelope.exhausted, true)
    }
}
