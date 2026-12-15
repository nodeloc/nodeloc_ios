import Foundation
import XCTest
@testable import NodelocCore

/// 「昵称 u/用户名」: the server's `author_name` reaches the reader as the
/// post's `name`; an empty one, or one an older server never sent, as none.
@MainActor
final class AuthorNameTests: XCTestCase {
    private func shapedName(_ json: String) throws -> String? {
        let post = try NodelocJSON.decode(NLPost.self, from: Data(json.utf8))
        let shaped = DiscourseShape.topicPost(post, canModerate: false)
        return try NodelocJSON.decode(TopicPost.self, from: JSONSerialization.data(withJSONObject: shaped)).name
    }

    func testNicknameBecomesTheName() throws {
        XCTAssertEqual(try shapedName(#"{"id":1,"post_number":1,"author":"boss","author_name":"站长老张","html":""}"#), "站长老张")
        XCTAssertNil(try shapedName(#"{"id":2,"post_number":2,"author":"bob","author_name":"","html":""}"#))
        XCTAssertNil(try shapedName(#"{"id":3,"post_number":3,"author":"carol","html":""}"#))
    }
}
