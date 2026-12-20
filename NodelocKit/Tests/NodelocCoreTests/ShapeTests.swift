import Foundation
import XCTest
@testable import NodelocCore

/// The adapter against payloads recorded from the backend's seed data: each
/// must decode as a DTO, shape into the app's model, and keep its meaning.
final class ShapeTests: XCTestCase {
    static func fixture(_ name: String) throws -> Data {
        guard let url = Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures") else {
            throw XCTSkip("missing fixture \(name)")
        }
        return try Data(contentsOf: url)
    }

    @MainActor
    private func primeNodes() throws {
        let nodes = try NodelocJSON.decode(NLNodeList.self, from: Self.fixture("nodes"))
        NodelocAdapterState.shared.reset()
        NodelocAdapterState.shared.store(nodes: nodes.nodes)
    }

    @MainActor
    func testTopicListShapesIntoLatestResponse() async throws {
        try primeNodes()
        let page = try NodelocJSON.decode(NLTopicPage.self, from: Self.fixture("topics"))
        XCTAssertFalse(page.topics.isEmpty)
        let latest: LatestResponse = try NodelocJSON.decode(object: DiscourseShape.latest(page.topics, hasMore: true))
        XCTAssertEqual(latest.topicList.topics.count, page.topics.count)
        XCTAssertNotNil(latest.topicList.moreTopicsUrl)

        let first = try XCTUnwrap(latest.topicList.topics.first)
        let source = page.topics[0]
        XCTAssertEqual(first.id, source.id)
        XCTAssertEqual(first.title, source.title)
        XCTAssertEqual(first.postsCount, (source.replyCount ?? 0) + 1)
        // The node resolves to its real id, so the screens can address it.
        let node = try XCTUnwrap(NodelocAdapterState.shared.nodesBySlug[source.nodeSlug])
        XCTAssertEqual(first.categoryId, node.id)
        // The author is reachable through posters → users, as FeedMapper reads it.
        let posterID = try XCTUnwrap(first.posters?.first?.userId)
        XCTAssertEqual(latest.users?.first { $0.id == posterID }?.username, source.author)
        // Times parse with the app's own parser.
        XCTAssertNotNil(DiscourseFormat.date(first.createdAt))
        // The row votes on the first post in place.
        XCTAssertEqual(first.opPostId, source.firstPostId)
        XCTAssertEqual(first.opVoteScore, source.voteScore)
        XCTAssertEqual(first.opVoteDirection, DiscourseShape.vote(direction: source.viewerVote ?? 0) == "up" ? .up : (source.viewerVote ?? 0) < 0 ? .down : VoteDirection.none)
    }

    @MainActor
    func testTopicDetailShapesIntoTopicResponse() async throws {
        try primeNodes()
        let detail = try NodelocJSON.decode(NLTopicDetail.self, from: Self.fixture("topic"))
        let topic: TopicResponse = try NodelocJSON.decode(object: DiscourseShape.topicResponse(detail))
        XCTAssertEqual(topic.id, detail.topic.id)
        XCTAssertEqual(topic.postStream.posts.count, detail.posts.count)
        let op = try XCTUnwrap(topic.postStream.posts.first)
        XCTAssertEqual(op.postNumber, 1)
        XCTAssertEqual(op.username, detail.posts[0].author)
        XCTAssertEqual(op.voteScore, detail.posts[0].score)
        XCTAssertFalse((op.cooked ?? "").isEmpty)
        // Edit/delete rights are the server's own answer.
        XCTAssertEqual(op.canEdit, detail.posts[0].canEdit)
        XCTAssertEqual(op.canDelete, detail.posts[0].canDelete)
        XCTAssertNotNil(detail.topic.hasLottery)
        XCTAssertNotNil(detail.topic.notificationLevel)
    }

    @MainActor
    func testThreadRebuildsTheReplyTree() async throws {
        let thread = try NodelocJSON.decode(NLThreadPage.self, from: Self.fixture("thread"))
        let roots: NestedTopicResponse = try NodelocJSON.decode(object: [
            "roots": DiscourseShape.nestedRoots(thread.posts, canModerate: false),
            "has_more_roots": false,
        ])
        let depthOne = thread.posts.filter { ($0.depth ?? 1) == 1 }
        XCTAssertEqual(roots.roots?.count, depthOne.count)
        // Every deeper row hangs under the post it replies to.
        for post in thread.posts where (post.depth ?? 1) > 1 {
            let parent = try XCTUnwrap(post.replyToPostNumber)
            let holder = roots.roots?.first { $0.postNumber == parent }
            XCTAssertTrue(holder?.children?.contains { $0.id == post.id } ?? false, "post \(post.postNumber) not under \(parent)")
        }
    }

    @MainActor
    func testNotificationsMapToFormatterTypes() async throws {
        let list = try NodelocJSON.decode(NLNotifications.self, from: Self.fixture("notifications"))
        let shaped: NotificationsResponse = try NodelocJSON.decode(object: [
            "notifications": list.notifications.map(DiscourseShape.notification),
        ])
        XCTAssertEqual(shaped.notifications.count, list.notifications.count)
        for (item, source) in zip(shaped.notifications, list.notifications) where source.kind == "system" {
            // System notices are shown by their own title.
            XCTAssertEqual(item.notificationType, 14)
            XCTAssertEqual(item.data?.topicTitle, source.data?["title"]?.string)
        }
    }

    @MainActor
    func testChatOverviewShapesChannelsAndDirects() async throws {
        let overview = try NodelocJSON.decode(NLChatOverview.self, from: Self.fixture("chat"))
        let shaped: ChatChannelsResponse = try NodelocJSON.decode(object: DiscourseShape.chatChannels(overview))
        XCTAssertEqual(shaped.publicChannels?.count, overview.channels.count)
        XCTAssertEqual(shaped.directMessageChannels?.count, overview.directs.count + overview.groups.count)
        if let direct = overview.directs.first {
            let channel = try XCTUnwrap(shaped.directMessageChannels?.first { $0.id == direct.id })
            XCTAssertTrue(channel.isDirectMessage)
            XCTAssertEqual(channel.chatable?.users?.first?.username, direct.with)
            // The adapter remembers that this id is read by username.
            XCTAssertEqual(NodelocAdapterState.shared.conversations[direct.id]?.username, direct.with)
        }
    }

    /// Node rooms (`nodes=1`) sit in the same list as channels, each with
    /// its `node` object; a quiet one counts mentions only.
    @MainActor
    func testChatOverviewShapesNodeRooms() async throws {
        let json = """
        {"channels":[],"groups":[],"directs":[],"directs_next":null,"unread_count":3,"nodes":[
          {"id":41,"slug":"indie","name":"独立开发","color":"#007A52","logo_url":null,"member_count":128,"private":false,
           "mode":"on","level":"quiet","member":true,"manager":false,"owner":false,"has_new":true,"unread_count":0,
           "mention_count":1,"excerpt":"上线了","last_sender":"carol","last_message_at":"2026-12-19T10:00:00+08:00"},
          {"id":42,"slug":"vps","name":"VPS","color":"#1D4ED8","logo_url":"https://cdn.example/vps.png","member_count":9,"private":true,
           "mode":"managers","level":"notify","member":true,"manager":true,"owner":true,"deny":"new_member",
           "deny_until":"2026-12-19T10:10:00+08:00","has_new":true,"unread_count":2,"mention_count":0,"excerpt":"",
           "last_kind":"image","last_sender":"dave","last_message_at":"2026-12-19T09:00:00+08:00"}
        ]}
        """
        let overview = try NodelocJSON.decode(NLChatOverview.self, from: Data(json.utf8))
        XCTAssertEqual(overview.nodes?.count, 2)
        let shaped: ChatChannelsResponse = try NodelocJSON.decode(object: DiscourseShape.chatChannels(overview))
        let quiet = try XCTUnwrap(shaped.publicChannels?.first { $0.id == 41 })
        XCTAssertFalse(quiet.isDirectMessage)
        XCTAssertEqual(quiet.title, "独立开发")
        XCTAssertEqual(quiet.node?.slug, "indie")
        XCTAssertEqual(quiet.node?.level, "quiet")
        XCTAssertEqual(quiet.node?.hasNew, true)
        XCTAssertEqual(quiet.node?.mentionCount, 1)
        XCTAssertNil(quiet.node?.deny)
        XCTAssertEqual(shaped.tracking?.state(for: 41)?.unreadCount, 0)
        XCTAssertEqual(shaped.tracking?.state(for: 41)?.mentionCount, 1)
        XCTAssertEqual(quiet.lastMessage?.user?.username, "carol")

        let loud = try XCTUnwrap(shaped.publicChannels?.first { $0.id == 42 })
        XCTAssertEqual(loud.node?.logoUrl, "https://cdn.example/vps.png")
        XCTAssertEqual(loud.node?.private, true)
        XCTAssertEqual(loud.node?.owner, true)
        XCTAssertEqual(loud.node?.deny, "new_member")
        XCTAssertNotNil(loud.node?.denyUntil)
        XCTAssertEqual(shaped.tracking?.state(for: 42)?.unreadCount, 2)
        // Read and written like a channel, by the conversation's id.
        XCTAssertEqual(NodelocAdapterState.shared.conversations[42]?.kind, .node)

        // An overview from a server that has no node rooms still decodes.
        let plain = try NodelocJSON.decode(NLChatOverview.self, from: Self.fixture("chat"))
        XCTAssertNil(plain.nodes)
    }

    @MainActor
    func testChatMessagesComeOldestFirst() async throws {
        let page = try NodelocJSON.decode(NLChatPage.self, from: Self.fixture("channel_messages"))
        let shaped: ChatMessagesResponse = try NodelocJSON.decode(object: DiscourseShape.chatMessages(page, channelID: 1))
        let ids = shaped.messages.map(\.id)
        XCTAssertEqual(ids, ids.sorted())
        XCTAssertEqual(ids.count, page.messages.count)
        XCTAssertNotNil(shaped.messages.first?.user?.username)
    }

    @MainActor
    func testUserProfileShapes() async throws {
        let profile = try NodelocJSON.decode(NLUserProfile.self, from: Self.fixture("user"))
        let shaped: UserResponse = try NodelocJSON.decode(object: DiscourseShape.userProfile(profile, avatar: nil))
        XCTAssertEqual(shaped.user.username, profile.user.username)
        XCTAssertEqual(shaped.user.postCount, profile.stats?.postCount)
        XCTAssertEqual(shaped.user.totalFollowers, profile.user.followerCount)
        XCTAssertEqual(shaped.user.isFollowed, profile.user.viewerFollowing)
        XCTAssertNotNil(profile.user.canMessage)
    }

    @MainActor
    func testCurrentUserShapes() async throws {
        let me = try NodelocJSON.decode(NLUserEnvelope.self, from: Self.fixture("me"))
        let shaped: CurrentUserResponse = try NodelocJSON.decode(object: DiscourseShape.currentUser(
            me.user, avatar: "/uploads/a.png", unreadNotifications: 3, unreadMessages: 1, balance: 42
        ))
        XCTAssertEqual(shaped.currentUser.username, me.user.username)
        XCTAssertEqual(shaped.currentUser.unreadNotifications, 3)
        XCTAssertEqual(shaped.currentUser.gamificationScore, 42)
    }

    @MainActor
    func testCategoriesNestSubcategories() async throws {
        let nodes = try NodelocJSON.decode(NLNodeList.self, from: Self.fixture("nodes"))
        let section = try XCTUnwrap(nodes.nodes.first { $0.parentId == nil })
        let children = nodes.nodes.filter { $0.parentId == section.id }
        let shaped: CategoriesResponse = try NodelocJSON.decode(object: [
            "category_list": ["categories": [DiscourseShape.category(section, children: children)]],
        ])
        XCTAssertEqual(shaped.categoryList.categories.first?.subcategoryList?.count, children.count)
    }

    @MainActor
    func testMyNodesMarkJoinedAndBell() async throws {
        try primeNodes()
        let mine = try NodelocJSON.decode(NLMyNodes.self, from: Self.fixture("my_nodes"))
        let joined = try XCTUnwrap(mine.joined.first)
        NodelocAdapterState.shared.myNodes = [joined.slug: joined]
        let node = try XCTUnwrap(NodelocAdapterState.shared.nodesBySlug[joined.slug])
        let category: DiscourseCategory = try NodelocJSON.decode(object: DiscourseShape.category(node))
        XCTAssertEqual(category.isJoined, true)
        XCTAssertEqual(category.notificationLevel, DiscourseShape.notificationLevel(node: joined.notificationLevel ?? "normal"))
    }

    @MainActor
    func testSearchAndUserPostsDecode() async throws {
        let search = try NodelocJSON.decode(NLSearchResults.self, from: Self.fixture("search"))
        XCTAssertFalse(search.posts?.isEmpty ?? true)
        let posts = try NodelocJSON.decode(NLUserPosts.self, from: Self.fixture("user_posts"))
        XCTAssertFalse(posts.posts.isEmpty)
        let notifications = try NodelocJSON.decode(NLNotifications.self, from: Self.fixture("notifications"))
        XCTAssertTrue(notifications.notifications.allSatisfy { $0.followingActor != nil })
    }
}
