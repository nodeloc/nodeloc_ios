import Foundation
import XCTest
@testable import NodelocCore

/// A group chat keeps its own name, who runs it, and says what happened in
/// words rather than 「系统消息」.
@MainActor
final class ChatGroupTests: XCTestCase {
    override func setUp() async throws {
        NodelocAdapterState.shared.reset()
    }

    private func group(_ last: String) throws -> ChatChannel {
        let json = """
        {"id": 9, "name": "周末爬山", "member_count": 3, "members": ["alice", "bob", "carol"], "owner": "alice",
         "owner_me": true, "unread_count": 0, "muted": false, "mention_count": 0,
         "last_message_at": "2026-12-22T10:00:00+08:00", \(last)}
        """
        let source = try NodelocJSON.decode(NLChatGroup.self, from: Data(json.utf8))
        return try NodelocJSON.decode(object: DiscourseShape.chatGroup(source))
    }

    func testGroupKeepsItsNameAndOwner() throws {
        let channel = try group(#""excerpt": "几点出发", "last_kind": "", "last_sender": "bob""#)
        XCTAssertEqual(channel.title, "周末爬山")
        XCTAssertEqual(channel.chatable?.group, true)
        XCTAssertEqual(channel.groupChat?.owner, "alice")
        XCTAssertEqual(channel.groupChat?.ownerMe, true)
        XCTAssertEqual(channel.groupChat?.memberCount, 3)
        // Who said it comes first, as several people talk here.
        let preview = try XCTUnwrap(channel.lastMessage?.excerpt)
        XCTAssertTrue(preview.hasPrefix("bob"))
        XCTAssertTrue(preview.hasSuffix("几点出发"))
    }

    func testEventPreviewSaysWhatHappened() throws {
        let channel = try group(
            #""excerpt": "", "last_kind": "event", "last_sender": "alice", "last_event": {"type": "group_renamed", "name": "周末爬山"}"#
        )
        let preview = try XCTUnwrap(channel.lastMessage?.excerpt)
        XCTAssertTrue(preview.contains("alice"))
        XCTAssertTrue(preview.contains("周末爬山"))
    }

    func testEventMessagesAreMarked() throws {
        let json = """
        {"messages": [
          {"id": 2, "sender": "alice", "html": "", "created_at": "2026-12-22T10:01:00+08:00",
           "event": {"type": "member_added", "users": [{"username": "dave"}]}},
          {"id": 1, "sender": "bob", "html": "<p>hi</p>", "created_at": "2026-12-22T10:00:00+08:00"}
        ]}
        """
        let page = try NodelocJSON.decode(NLChatPage.self, from: Data(json.utf8))
        let response: ChatMessagesResponse = try NodelocJSON.decode(object: DiscourseShape.chatMessages(page, channelID: 9))
        XCTAssertNil(response.messages.first { $0.id == 1 }?.isEvent)
        let event = try XCTUnwrap(response.messages.first { $0.id == 2 })
        XCTAssertEqual(event.isEvent, true)
        XCTAssertTrue(event.message?.contains("dave") == true)
    }
}
