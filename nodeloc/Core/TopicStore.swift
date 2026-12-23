//
//  TopicStore.swift
//  nodeloc
//
//  Loads a single topic's full body + replies for the post-detail overlay.
//

import Foundation
import UIKit

/// How the top-level reply threads are ordered — mirrors Discourse's post
/// stream orderings (chronological by default, plus newest and most-liked).
enum ReplySort: String, CaseIterable, Identifiable {
    case oldest
    case newest
    case mostLiked

    var id: String { rawValue }

    var label: String {
        switch self {
        case .oldest: return AppString("最早回复")
        case .newest: return AppString("最新回复")
        case .mostLiked: return AppString("最多点赞")
        }
    }

    var icon: String {
        switch self {
        case .oldest: return "arrow.up"
        case .newest: return "arrow.down"
        case .mostLiked: return "heart"
        }
    }

    var detail: String {
        switch self {
        case .oldest: return AppString("按发布时间从早到晚")
        case .newest: return AppString("最新的回复在前")
        case .mostLiked: return AppString("点赞最多的在前")
        }
    }

    /// The value Discourse's nested view expects for `?sort=`.
    var apiValue: String {
        switch self {
        case .oldest: return "old"
        case .newest: return "new"
        case .mostLiked: return "top"
        }
    }

    /// Orders the root posts of each thread.
    var rootComparator: (TopicPost, TopicPost) -> Bool {
        switch self {
        case .oldest:
            return { ($0.postNumber ?? 0) < ($1.postNumber ?? 0) }
        case .newest:
            return { ($0.postNumber ?? 0) > ($1.postNumber ?? 0) }
        case .mostLiked:
            return { lhs, rhs in
                if lhs.likeCount != rhs.likeCount { return lhs.likeCount > rhs.likeCount }
                return (lhs.postNumber ?? 0) < (rhs.postNumber ?? 0)
            }
        }
    }
}

/// Tracks which posts the reader sees and for how long, then reports it to
/// Discourse (POST /topics/timings). That marks the posts read, accrues the
/// user's read time and posts-read count, and clears the topic's unread dot —
/// the same bookkeeping the web client's screen tracker does.
@MainActor
final class TopicReadTracker {
    private let client = DiscourseClient()
    private var topicID: Int?
    /// Post numbers currently on screen.
    private var visible: Set<Int> = []
    /// Unsent read time per post number, and total time in the topic, in ms.
    private var pendingByPost: [Int: Int] = [:]
    private var pendingTopicTime = 0

    func begin(topicID: Int) {
        self.topicID = topicID
        visible = [1]        // the first post is on screen when a topic opens
        furthest = 1
        pendingByPost = [:]
        pendingTopicTime = 0
    }

    /// The furthest floor that has been on screen, for 浏览记录.
    private(set) var furthest = 1

    func setVisible(_ postNumber: Int, _ isVisible: Bool) {
        if isVisible { visible.insert(postNumber); furthest = max(furthest, postNumber) } else { visible.remove(postNumber) }
    }

    /// Called on a ~1s heartbeat: credit the elapsed time to on-screen posts.
    func tick(elapsedMs: Int = 1000) {
        guard topicID != nil, !visible.isEmpty else { return }
        for postNumber in visible {
            pendingByPost[postNumber, default: 0] += elapsedMs
        }
        pendingTopicTime += elapsedMs
    }

    /// Sends and clears accumulated timings. A no-op when nothing is pending.
    func flush() async {
        guard let topicID, !pendingByPost.isEmpty else { return }
        let timings = pendingByPost
        let time = pendingTopicTime
        pendingByPost = [:]
        pendingTopicTime = 0
        try? await client.sendTopicTimings(topicID: topicID, topicTimeMs: time, timings: timings)
    }
}

@MainActor
@Observable
final class TopicStore {
    private let client = DiscourseClient()

    /// Parsed body of the first post. Replaces the old plain-text `body`.
    var content = PostContent.empty
    var comments: [PostComment] = []
    var isLoading = false
    var isLoadingMore = false
    var isSubmitting = false
    var totalReplyCount = 0
    var firstAuthor: UserProfileTarget?
    /// OP author's worn title and flair badge.
    var firstAuthorTitle: String?
    /// discourse-custom-badge styles for the 头衔 worn in this topic, keyed by
    /// the title text. Resolved here rather than per row: the catalog is an
    /// actor, and one lookup per visible reply would be an await inside every
    /// cell for a value that repeats across posts by the same group.
    private(set) var titleStyles: [String: TitleStyle] = [:]
    /// The OP's 小尾巴 from discourse-mobile, shown beside its timestamp.
    var firstPostSource: String?
    /// The verified device the OP was sent from (发帖设备).
    var firstPostVia: PostedVia?
    /// When the OP was *written*. The `Post` a list hands over carries the
    /// topic's bump time — right for a feed row, which sorts by activity, wrong
    /// for the author line of the first post.
    var firstPostTime: String?
    /// Bodies fetched back for replies the server blanked because their author
    /// is on this viewer's ignore list. Kept beside the posts rather than folded
    /// into them: `TopicPost.cooked` is a `let`, and rebuilding a 40-field DTO
    /// to patch one string is worse than a lookup at row-build time.
    private var revealedContent: [Int: PostContent] = [:]
    /// Replies whose reveal is in flight, so the row can show a spinner.
    private(set) var revealingPostIDs: Set<Int> = []

    // MARK: Translation (mobile-api.md 帖子翻译)

    /// Posts switched to their original by the reader.
    private var originalShownPostIDs: Set<Int> = []
    /// Translations fetched from the language menu
    /// (`POST /posts/{id}/translation`), by post and language.
    private var requestedTranslations: [Int: [String: (content: PostContent, title: String?, sourceName: String?)]] = [:]
    /// The language picked for a post; the reader's own when it has none.
    private var pickedLocales: [Int: String] = [:]
    private var translatingPostIDs: Set<Int> = []
    /// Posts the server said are already in the reader's language.
    private var sameLanguagePostIDs: Set<Int> = []
    /// The first post as last loaded, to redraw it on a toggle.
    private var firstPostRecord: TopicPost?
    /// The topic's original title when `topicTitle` is a translation.
    private(set) var originalTitle: String?
    /// The first post's note; it switches the title along with the body.
    private(set) var firstPostTranslation: PostTranslation?
    /// The title to show: the original while the first post shows its own.
    var shownTitle: String? {
        guard let id = firstPostID, originalShownPostIDs.contains(id) else {
            return firstPostID.flatMap { requestedTranslation(for: $0)?.title }
        }
        return originalTitle
    }
    /// Replies this topic has pinned. The nested endpoint reports the whole set
    /// rather than a flag per post, and already returns a pinned root first.
    private(set) var pinnedPostIDs: Set<Int> = []
    /// The viewer's permissions on the topic and the OP, straight from the
    /// server. Absent flags mean "no", which is how a node moderator's rights
    /// stay inside their node without the app knowing the boundary.
    /// The accepted best answer, and whether this reader may accept one. The
    /// server already applies the rules (help tag present, reader is the author
    /// or can moderate the node), so the "Accept" action follows it rather than
    /// re-deriving them. The id goes nil once that reply is deleted or hidden,
    /// even while the topic stays solved.
    /// Set when a manager hid or deleted this topic's first post. Drives the
    /// panel the design calls 帖子被移除并扣除声望 — the author, the managers and
    /// everyone else each see the slice the server sent them.
    private(set) var removal: TopicRemoval?
    /// The original topic, when this one is a repost. The first post then
    /// holds only what the reposter wrote, and the reader draws this under it.
    private(set) var repost: RepostOrigin?
    private(set) var acceptedAnswerPostID: Int?
    /// The best answer's floor and author, for the 最佳答案 block when the
    /// reply itself isn't loaded yet.
    private(set) var acceptedAnswerPostNumber: Int?
    private(set) var acceptedAnswerUsername: String?
    private(set) var acceptedAnswerBy: String?
    /// The topic's tags, shown under the title.
    private(set) var topicTags: [String] = []
    private(set) var canAcceptAnswer = false
    private(set) var canEditTopic = false
    private(set) var canDeleteTopic = false
    private(set) var canCloseTopic = false
    private(set) var canPinTopic = false
    private(set) var canEditFirstPost = false
    /// Times the first post was edited since publishing (`version - 1`).
    private(set) var firstPostEditCount = 0
    private(set) var canDeleteFirstPost = false
    private(set) var isTopicClosed = false
    /// 精华, and whether this reader manages the topic's node at all — the
    /// gate for 版主操作 and 处理帖子和作者.
    private(set) var isTopicFeatured = false
    private(set) var canModerateTopic = false
    /// Discourse features a topic three different ways, and they are not
    /// interchangeable: a node pin tops one node's lists, a global pin tops
    /// every list, and a banner floats above every page. On top of that each
    /// reader may clear a pin for themselves. All four states live here.
    private(set) var isTopicPinned = false
    private(set) var isTopicPinnedGlobally = false
    private(set) var topicPinnedUntil: Date?
    /// The pin is in place but this reader dismissed it (`unpinned`).
    private(set) var isPinClearedForMe = false
    private(set) var isTopicBanner = false
    private(set) var canBannerTopic = false
    private(set) var topicCategoryID: Int?
    private(set) var topicTitle = ""
    /// The topic's slug, so links built for sharing or reposting are the
    /// canonical `/t/{slug}/{id}` rather than the id-only redirect.
    private(set) var topicSlug: String?
    var firstAuthorFlairURL: URL?
    /// The OP's badge in this topic's node (节点用户标识).
    private(set) var firstAuthorNodeFlair: NodeFlair?
    /// Whether the current user has liked the OP.
    var firstPostLikedByMe = false
    /// The OP's reaction tally, for the summary beside its actions.
    private(set) var firstPostReactions: [PostReaction] = []
    /// discourse-vote on the OP. Nil score means voting doesn't apply here.
    private(set) var firstPostVoteScore: Int?
    private(set) var firstPostVoteCount: Int?
    private(set) var firstPostVoteDirection: VoteDirection = .none
    private(set) var firstPostCanVoteUp = false
    private(set) var firstPostCanVoteDown = false
    /// The first post is hidden; why, when this reader may know.
    private(set) var firstPostHidden: PostHiddenState?
    /// Replies this reader just posted that went to review (`held`), shown
    /// as waiting even before the server says why they are hidden.
    private var heldPostIDs: Set<Int> = []
    /// The last reply went to review rather than being published.
    private(set) var lastReplyHeld = false
    /// The OP's like count (kept here so the toggle can update it live).
    var firstPostLikeCount = 0
    /// Plugin payloads for the first post and the topic.
    var firstPostPolls: [PostPoll] = []
    var myPollVotes: [String: [String]] = [:]
    var lottery: PostLottery?
    /// The first post's 担保交易, when the topic has one.
    private(set) var trade: NLTrade?
    var redEnvelope: TopicRedEnvelope?
    /// How top-level reply threads are ordered.
    private(set) var replySort: ReplySort = .oldest
    private(set) var firstPostID: Int?
    /// Replies that arrived while the reader was open and haven't been shown.
    ///
    /// Held rather than inserted, deliberately: dropping a reply into the
    /// middle of a page someone is reading moves the text under their thumb.
    /// Reddit's answer is a pill that says how many are waiting and lets the
    /// reader decide, which is what this feeds.
    private(set) var pendingUpdateIDs: [Int] = []
    var pendingUpdateCount: Int { pendingUpdateIDs.count }

    /// Whether a signed-in reader may reply here, and what stands in the way.
    enum ReplyGate: Equatable {
        case open
        /// Only the node's members may reply, and this reader isn't one yet.
        case joinNode(slug: String)
        /// Nothing the reader can do about it from here; why.
        case closed(String)
    }
    private(set) var replyGate: ReplyGate = .open
    /// `permissions.reply` as last loaded; nil when the server didn't say.
    private var canReplyHere: Bool?

    /// Live topic events, over the same MessageBus transport chat uses.
    private let bus = MessageBusClient()
    private var liveTopicID: Int?

    /// Whether this topic is a private message.
    ///
    /// PMs differ in more than styling: their replies are not served by the
    /// nested-replies route, and there is no reply tree to draw.
    private(set) var isPrivateMessage = false
    /// The `post_stream` from the last fetch, so the PM branch can build its
    /// replies without asking again.
    private var privateMessagePosts: [TopicPost] = []
    private var loadedID: Int?
    private var topicID: Int?
    private var allPosts: [TopicPost] = []
    private var streamPostIDs: [Int] = []
    private var loadedPostIDs: Set<Int> = []
    private let pageSize = 20
    // Nested-view (/n/…) reply state: replies come from the server already
    // sorted, so no client-side reordering.
    private var nestedRoots: [TopicPost] = []
    private var nestedPage = 0
    private(set) var nestedHasMore = false
    /// Next children page to fetch per parent post number, and which parents
    /// have a fetch in flight (drives the per-node "load more" spinner).
    private var childPages: [Int: Int] = [:]
    private(set) var loadingChildren: Set<Int> = []
    /// Parsed bodies keyed by post id + edit version, so scrolling back through
    /// a long topic doesn't re-parse HTML that hasn't changed.
    private let contentCache = ParsedContentCache.shared

    var hasMoreComments: Bool { nestedHasMore }

    /// Why the last load failed, or nil. Drives the reader's failure state.
    private(set) var loadError: String?
    /// The server's code and sentence when it refused the topic
    /// (`not_found`, `login_required`, `trust_level_too_low`, `node_banned`).
    private(set) var loadErrorCode: String?
    private(set) var loadErrorMessage: String?
    /// Which kind of failure, because the reader is told a different thing and
    /// offered a different action for each.
    private(set) var loadFailure: LoadFailure?

    enum LoadFailure {
        /// 403 — the account may not read this topic (a private message, a
        /// staff category). Retrying will be refused just the same.
        case denied
        /// 404 — deleted, or never existed. Also not worth a retry.
        case missing
        /// Network, decoding, a 5xx: worth trying again.
        case temporary
    }

    func load(topicID: Int) async {
        guard loadedID != topicID else { return }
        loadError = nil
        loadFailure = nil
        loadErrorCode = nil
        loadErrorMessage = nil
        // Only a *different* topic gets cleared. Reloading the one already on
        // screen — what posting a reply does — used to empty `content` and
        // `comments` first, which pulled the whole scroll content out from
        // under a reader who was scrolled into the thread: the offset survived
        // the collapse and the page came back blank. Refreshing in place keeps
        // what's on screen until there's something newer to replace it with.
        let isRefresh = self.topicID == topicID
        self.topicID = topicID
        isLoading = true
        if !isRefresh {
            content = .empty
            comments = []
            totalReplyCount = 0
            firstAuthor = nil
            firstAuthorTitle = nil
            titleStyles = [:]
            firstPostSource = nil
            firstPostVia = nil
            firstPostTime = nil
            pinnedPostIDs = []
            revealedContent = [:]
            revealingPostIDs = []
            removal = nil
            repost = nil
            acceptedAnswerPostID = nil
            acceptedAnswerPostNumber = nil
            acceptedAnswerUsername = nil
            acceptedAnswerBy = nil
            topicTags = []
            canAcceptAnswer = false
            canEditTopic = false
            canDeleteTopic = false
            canCloseTopic = false
            canPinTopic = false
            canBannerTopic = false
            canModerateTopic = false
            isTopicFeatured = false
            canEditFirstPost = false
            firstPostEditCount = 0
            canDeleteFirstPost = false
            firstAuthorFlairURL = nil
            firstAuthorNodeFlair = nil
            firstPostLikedByMe = false
            firstPostReactions = []
            firstPostVoteScore = nil
            firstPostVoteCount = nil
            firstPostVoteDirection = .none
            firstPostCanVoteUp = false
            firstPostCanVoteDown = false
            firstPostHidden = nil
            firstPostLikeCount = 0
            firstPostPolls = []
            myPollVotes = [:]
            lottery = nil
            trade = nil
            redEnvelope = nil
            nestedRoots = []
            replyGate = .open
            canReplyHere = nil
        }
        // Disk first, so a topic that has been read before draws immediately
        // and the network merely updates it. `isLoading` stays true underneath:
        // the skeleton is keyed on there being no content, so it does not show.
        if !isRefresh,
           let snapshot = TopicSnapshot.load(id: topicID),
           let cached = try? DiscourseClient.decodeTopic(snapshot.data) {
            await apply(topic: cached)
        }
        // The reply thread doesn't depend on the topic response, so it is
        // requested alongside it instead of after it; `loadNested` picks it up.
        let prefetchSort = replySort.apiValue
        let prefetchClient = client
        nestedPrefetch = (topicID, prefetchSort, Task {
            try? await prefetchClient.nestedTopicWithRaw(id: topicID, sort: prefetchSort, page: 0)
        })
        do {
            let (topic, raw) = try await client.topicWithRaw(id: topicID)
            await apply(topic: topic)
            // Saved after applying, so a payload that somehow breaks `apply`
            // isn't the one kept for next time.
            TopicSnapshot.save(raw, id: topicID)
            Task.detached(priority: .utility) { TopicSnapshot.prune() }
            loadedID = topicID
            Task { await resolveReplyGate() }
        } catch {
            // Recorded rather than swallowed. The old comment here said the
            // overlay falls back to the excerpt — true for a row tapped in a
            // list, which carries a title and an excerpt, and false for every
            // topic opened by *id*: a notification, a link, a push. That
            // placeholder has neither, so a failed load drew a blank page with
            // no title, no body and no explanation.
            loadError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            // 403 is the answer for a topic this account may not read — a
            // private message, a staff category — and it is not worth a retry
            // button, so the overlay offers the web page instead.
            if case DiscourseError.badResponse(let status, let message, let code) = error {
                loadErrorCode = code
                loadErrorMessage = message
                loadFailure = switch status {
                case 403: .denied
                case 404: .missing
                default: .temporary
                }
            } else {
                loadFailure = .temporary
            }
        }
        if isPrivateMessage {
            // A private message's replies come from the topic's own
            // `post_stream`, which was already fetched and parsed above.
            //
            // Not from the nested view: that is discourse-community's route
            // for public categories, and for a PM it answers with nothing — so
            // a message thread showed its first post and then stopped, which
            // is what "看不到回复" was. A PM has no reply tree to render
            // anyway; it is a flat conversation.
            nestedPrefetch?.task.cancel()
            nestedPrefetch = nil
            nestedRoots = Array(privateMessagePosts.dropFirst())
            comments = buildNestedComments(from: nestedRoots)
            totalReplyCount = nestedRoots.count
            // Nothing to page: `post_stream` came back whole, and the nested
            // route — which is what `nestedHasMore` describes — was not asked.
            nestedHasMore = false
        } else {
            // Replies come from the nested view (server-sorted).
            await loadNested(reset: true)
        }
        isLoading = false
    }

    /// Spreads a decoded topic across the store's state.
    ///
    /// Split out so the same code serves both callers: the network response,
    /// and a snapshot read off disk. Two copies of a hundred assignments would
    /// drift, and the one that drifted would be the cached path — the one
    /// nobody looks at while it works.
    private func apply(topic: TopicResponse) async {
        let posts = topic.postStream.posts
        // Kept for the private-message branch below, which builds its
        // reply list from these rather than from the nested endpoint.
        privateMessagePosts = posts
        firstPostID = posts.first?.id
        if let firstPost = posts.first {
            firstAuthor = UserProfileTarget(
                // The OP always has one; only the nested view's deleted-reply
                // stub omits it.
                username: firstPost.username ?? "",
                displayName: firstPost.name,
                avatarURL: firstPost.avatarTemplate.flatMap { client.avatarURL(template: $0, size: 120) }
            )
            firstPostPolls = firstPost.polls ?? []
            myPollVotes = firstPost.pollsVotes ?? [:]
            lottery = firstPost.lottery
            firstAuthorTitle = firstPost.userTitle
            firstPostSource = firstPost.mobileSource
            firstPostVia = firstPost.postedVia
            firstPostTime = DiscourseFormat.relative(firstPost.createdAt)
            canEditFirstPost = firstPost.canEdit ?? false
            firstPostEditCount = max(0, (firstPost.version ?? 1) - 1)
            canDeleteFirstPost = firstPost.canDelete ?? false
            firstAuthorFlairURL = Self.flairImageURL(firstPost.flairUrl)
            firstAuthorNodeFlair = firstPost.nodeFlair
            firstPostLikedByMe = firstPost.likedByMe
            firstPostReactions = firstPost.reactions ?? []
            firstPostVoteScore = firstPost.voteScore
            firstPostVoteCount = firstPost.voteCount
            firstPostVoteDirection = Self.direction(for: firstPost)
            firstPostCanVoteUp = firstPost.canVoteUp ?? true
            firstPostCanVoteDown = firstPost.canVoteDown ?? false
            firstPostHidden = hiddenState(for: firstPost)
            firstPostLikeCount = firstPost.likeCount
        }
        redEnvelope = topic.redEnvelope
        totalReplyCount = max(0, (topic.postsCount ?? 1) - 1)
        // Localized when a translation exists; `title` is never rewritten.
        topicTitle = DiscourseFormat.displayTitle(
            title: topic.title,
            fancyTitle: topic.fancyTitle,
            isLocalized: topic.fancyTitleLocalized
        )
        topicSlug = topic.slug
        // `firstAuthorTitle` is already set above, and unlike `firstPost`
        // it's in scope here.
        await resolveTitleStyles(for: Array(posts.prefix(1)))
        isTopicClosed = topic.closed ?? false
        isTopicFeatured = topic.featured ?? false
        hasTrade = topic.hasTrade ?? false
        canModerateTopic = topic.details?.canModerate ?? false
        canReplyHere = topic.details?.canReply
        // `pinned_at`, not `pinned`: the latter is already filtered by this
        // reader's own dismissal, so a moderator who cleared the pin for
        // themselves would be offered 置顶 on a topic that is pinned.
        isTopicPinned = topic.pinnedAt != nil
        isTopicPinnedGlobally = topic.pinnedGlobally ?? false
        topicPinnedUntil = DiscourseFormat.date(topic.pinnedUntil)
        isPinClearedForMe = topic.unpinned ?? false
        isTopicBanner = topic.archetype == "banner"
        isPrivateMessage = topic.archetype == "private_message"
        topicCategoryID = topic.categoryId
        let details = topic.details
        canEditTopic = details?.canEdit ?? false
        canDeleteTopic = details?.canDelete ?? false
        canCloseTopic = details?.canCloseTopic ?? details?.canModerate ?? false
        canPinTopic = details?.canPinUnpinTopic ?? false
        canBannerTopic = details?.canBannerTopic ?? false
        removal = topic.removal
        repost = RepostOrigin(topic.repost)
        acceptedAnswerPostID = topic.acceptedAnswer?.postId
        acceptedAnswerPostNumber = topic.acceptedAnswer?.postNumber
        acceptedAnswerUsername = topic.acceptedAnswer?.username
        acceptedAnswerBy = topic.acceptedAnswer?.acceptedBy
        topicTags = topic.tags ?? []
        canAcceptAnswer = topic.canAcceptAnswer ?? false

        // Parse the OP off the main actor before touching @Observable state.
        await parseContents(for: posts)
        // Only when there is one: a response without posts shouldn't blank
        // a body that's already rendered.
        if let firstPost = posts.first {
            originalTitle = (topic.titleTranslated ?? false) ? topic.originalTitle : nil
            firstPostRecord = firstPost
            refreshFirstPost()
        }
    }

    // MARK: Who may reply

    /// Works out why this reader can't reply, when the server says they can't:
    /// the topic only carries the yes or no, the node carries its policy.
    private func resolveReplyGate() async {
        guard DiscourseAuth.shared.isAuthenticated, canReplyHere == false else {
            replyGate = .open
            return
        }
        if isTopicClosed {
            replyGate = .closed(AppString("主题已关闭，不能再回复"))
            return
        }
        let asked = topicID
        guard let slug = topicNodeSlug,
              let node = try? await client.nodeReplyPolicy(slug: slug),
              asked == topicID, canReplyHere == false else { return }
        replyGate = switch node.policy {
        case "members" where !node.joined: .joinNode(slug: slug)
        case "moderators": .closed(AppString("这个节点只有版主可以回复"))
        case "groups": .closed(AppString("这个节点只有指定的用户组可以回复"))
        default: .closed(AppString("你暂时不能在这个节点回复"))
        }
    }

    /// Joins the topic's node so the reader can reply. Returns whether they
    /// can now.
    func joinNodeToReply() async -> Bool {
        guard case .joinNode = replyGate, let categoryID = topicCategoryID else { return replyGate == .open }
        do {
            let joined = try await client.joinNode(categoryID: categoryID).joined ?? true
            guard joined else { return false }
            NodeMembership.announce(id: categoryID, joined: true)
            nodeMembershipChanged(id: categoryID, joined: true)
            return true
        } catch {
            ToastCenter.shared.showError(error)
            return false
        }
    }

    /// The reader joined the node somewhere else (its page, a card).
    func nodeMembershipChanged(id: Int, joined: Bool) {
        guard joined, id == topicCategoryID, case .joinNode = replyGate else { return }
        canReplyHere = true
        replyGate = .open
    }

    // MARK: Translation

    /// The language the reader reads in, as the server names it (`zh-CN`,
    /// `en`): the language chosen in 设置, else the app's own.
    static var readerLocale: String {
        if let chosen = ServerLanguage.choice?.code { return chosen }
        switch AppLanguage.resolved {
        case .simplifiedChinese: return "zh-CN"
        case .traditionalChinese: return "zh-TW"
        default: return AppLanguage.resolved.discourseCode.replacingOccurrences(of: "_", with: "-")
        }
    }

    /// Same language when the tags match, or one has no region and the
    /// languages do (`en` and `en-US`). Chinese scripts stay apart.
    private static func sameLanguage(_ a: String, _ b: String) -> Bool {
        let x = a.lowercased(), y = b.lowercased()
        if x == y { return true }
        let px = x.split(separator: "-").first.map(String.init) ?? x
        let py = y.split(separator: "-").first.map(String.init) ?? y
        guard px == py, px != "zh" else { return false }
        return !x.contains("-") || !y.contains("-")
    }

    private func translation(for post: TopicPost, isFirst: Bool = false) -> PostTranslation? {
        if post.deletedPostPlaceholder == true || post.hidden == true || post.ignoredPostPlaceholder == true {
            return nil
        }
        let reader = Self.readerLocale
        let requested = requestedTranslations[post.id] ?? [:]
        let hasReaderVersion = hasServerTranslation(post, isFirst: isFirst) || requested[reader] != nil
        let isSignedIn = DiscourseAuth.shared.isAuthenticated
        if !hasReaderVersion, requested.isEmpty, !translatingPostIDs.contains(post.id) {
            guard isSignedIn, let source = post.sourceLocale,
                  !sameLanguagePostIDs.contains(post.id),
                  !Self.sameLanguage(source, reader) else { return nil }
        }

        // Translating is for signed-in readers; a guest gets what is there.
        var languages = ServerLanguage.all.filter { language in
            if language.code == reader { return true }
            guard isSignedIn else { return false }
            return post.sourceLocale.map { !Self.sameLanguage($0, language.code) } ?? true
        }
        if let own = languages.firstIndex(where: { $0.code == reader }) {
            languages.insert(languages.remove(at: own), at: 0)
        }
        // Nothing translated on screen yet counts as the original.
        let picked = pickedLocales[post.id] ?? reader
        let isShowingOriginal = originalShownPostIDs.contains(post.id)
            || (requested[picked] == nil && !(picked == reader && hasReaderVersion))
        return PostTranslation(
            sourceName: requested.values.lazy.compactMap(\.sourceName).first
                ?? post.sourceName
                ?? ServerLanguage.all.first { $0.code == post.sourceLocale }?.name,
            languages: languages,
            readyCount: 1 + Set(requested.keys).union(hasReaderVersion ? [reader] : []).count,
            shownLocale: isShowingOriginal ? nil : picked,
            isTranslating: translatingPostIDs.contains(post.id)
        )
    }

    /// Whether the server sent the post in the reader's language along with
    /// its original.
    private func hasServerTranslation(_ post: TopicPost, isFirst: Bool) -> Bool {
        (post.translated == true && post.originalCooked != nil) || (isFirst && originalTitle != nil)
    }

    /// The fetched translation in the language picked for this post.
    private func requestedTranslation(for postID: Int) -> (content: PostContent, title: String?, sourceName: String?)? {
        requestedTranslations[postID]?[pickedLocales[postID] ?? Self.readerLocale]
    }

    /// The body to draw: the original when switched to it, a requested
    /// translation, a revealed ignored reply, else what the server sent.
    private func displayContent(for post: TopicPost) -> PostContent {
        if originalShownPostIDs.contains(post.id) {
            if post.translated == true, let original = post.originalCooked {
                return parsedOriginal(original, for: post)
            }
            return parsedContent(for: post)
        }
        if let requested = requestedTranslation(for: post.id) { return requested.content }
        return revealedContent[post.id] ?? parsedContent(for: post)
    }

    private func parsedOriginal(_ html: String, for post: TopicPost) -> PostContent {
        let key = "\(post.id)-\(post.version ?? 0)-original-\(html.hashValue)"
        if let cached = contentCache.content(forKey: key) { return cached }
        let parsed = PostHTMLParser.parseSync(html)
        contentCache.insert(parsed, forKey: key)
        return parsed
    }

    private func refreshFirstPost() {
        guard let first = firstPostRecord else { return }
        content = displayContent(for: first)
        firstPostTranslation = translation(for: first, isFirst: true)
    }

    private func findPost(_ id: Int) -> TopicPost? {
        if firstPostRecord?.id == id { return firstPostRecord }
        return flatten(nestedRoots).first { $0.id == id }
    }

    /// Shows one post (and, for the first post, the title) in the language
    /// picked from its menu; nil is the original. A translation not at hand is
    /// asked for: stored ones come back at once, others are translated now
    /// (signed in, 30 an hour).
    func showPost(_ postID: Int, in locale: String?) async {
        guard let post = findPost(postID), !translatingPostIDs.contains(postID) else { return }
        guard let locale else {
            originalShownPostIDs.insert(postID)
            redrawTranslation(postID)
            return
        }
        let isAtHand = requestedTranslations[postID]?[locale] != nil
            || (locale == Self.readerLocale && hasServerTranslation(post, isFirst: postID == firstPostID))
        if isAtHand {
            pickedLocales[postID] = locale
            originalShownPostIDs.remove(postID)
            redrawTranslation(postID)
            return
        }

        translatingPostIDs.insert(postID)
        redrawTranslation(postID)
        defer {
            translatingPostIDs.remove(postID)
            redrawTranslation(postID)
        }
        do {
            let result = try await client.translatePost(id: postID, locale: locale)
            if result.same == true || (result.html ?? "").isEmpty {
                // Already written in that language: the original is it.
                if locale == Self.readerLocale { sameLanguagePostIDs.insert(postID) }
                originalShownPostIDs.insert(postID)
                return
            }
            let parsed = await PostHTMLParser.parse(NodelocMarkup.cooked(result.html ?? ""))
            requestedTranslations[postID, default: [:]][locale] = (parsed, result.title, result.sourceName ?? post.sourceName)
            pickedLocales[postID] = locale
            originalShownPostIDs.remove(postID)
        } catch {
            ToastCenter.shared.showError(error)
        }
    }

    private func redrawTranslation(_ postID: Int) {
        if postID == firstPostID { refreshFirstPost() } else { comments = buildNestedComments(from: nestedRoots) }
    }

    /// Spreads a decoded reply page across the store — from the network or
    /// from a snapshot, which is why it is not inline in `loadNested`.
    private func applyNested(_ response: NestedTopicResponse, reset: Bool) async {
        let roots = response.roots ?? []
        if let pinned = response.pinnedPostIds { pinnedPostIDs = Set(pinned) }
        if reset {
            nestedRoots = roots
        } else {
            // Replies posted since the previous page shift the server's
            // offsets, so a later page can repeat roots already shown. Rows
            // are keyed on post id; a repeat would duplicate SwiftUI identity.
            let loaded = Set(flatten(nestedRoots).map(\.id))
            nestedRoots.append(contentsOf: roots.filter { !loaded.contains($0.id) })
        }
        nestedHasMore = response.hasMoreRoots?.value ?? false
        await parseContents(for: flatten(nestedRoots))
        comments = buildNestedComments(from: nestedRoots)
        await resolveTitleStyles(for: flatten(nestedRoots))
    }

    /// Loads (or appends) the nested reply tree for the current `replySort`.
    /// The first reply page, requested together with the topic.
    private var nestedPrefetch: (topicID: Int, sort: String, task: Task<(response: NestedTopicResponse, raw: Data)?, Never>)?

    private func loadNested(reset: Bool) async {
        guard let topicID else { return }
        if reset {
            nestedPage = 0
            childPages = [:]
            loadingChildren = []
        } else {
            nestedPage += 1
            isLoadingMore = true
        }
        defer { if !reset { isLoadingMore = false } }
        // The first page from disk before the request, so a revisited topic
        // shows its thread rather than three placeholder rows. Only page 0:
        // deeper pages are reached by scrolling, where a spinner is expected.
        if reset,
           let cached = TopicSnapshot.loadReplies(id: topicID, sort: replySort.apiValue),
           let response = try? DiscourseClient.decodeNestedTopic(cached) {
            await applyNested(response, reset: true)
        }
        let sort = replySort
        // The first page may already be on its way (started with the topic).
        var prefetched: (response: NestedTopicResponse, raw: Data)?
        if reset, let pending = nestedPrefetch, pending.topicID == topicID, pending.sort == sort.apiValue {
            nestedPrefetch = nil
            prefetched = await pending.task.value
        }
        do {
            let (response, raw) = try await {
                if let prefetched { return prefetched }
                return try await client.nestedTopicWithRaw(
                    id: topicID,
                    sort: sort.apiValue,
                    page: nestedPage
                )
            }()
            if reset { TopicSnapshot.saveReplies(raw, id: topicID, sort: sort.apiValue) }
            // The sort or the topic changed while this page was in flight; its
            // rows belong to a list that is no longer on screen.
            guard sort == replySort, topicID == self.topicID else { return }
            await applyNested(response, reset: reset)
        } catch {
            // A failed next page is retried by the sentinel, so it has to ask
            // for the same page again rather than skip past it.
            if !reset { nestedPage = max(0, nestedPage - 1) }
            // Deliberately keeps whatever is already on screen. Emptying the
            // rows here meant one failed refresh — a 429 right after posting is
            // the easy way to get one — replaced a perfectly good thread with a
            // blank page.
            if reset, nestedRoots.isEmpty { comments = [] }
        }
    }

    func isLoadingChildren(_ postNumber: Int) -> Bool {
        loadingChildren.contains(postNumber)
    }

    /// Fetches the next page of direct replies under one post and splices them
    /// into that node, then rebuilds the thread rows.
    func loadMoreChildren(parentPostNumber: Int) async {
        guard let topicID, !loadingChildren.contains(parentPostNumber) else { return }
        loadingChildren.insert(parentPostNumber)
        defer { loadingChildren.remove(parentPostNumber) }

        let page = childPages[parentPostNumber] ?? 0
        do {
            let response = try await client.nestedChildren(
                topicID: topicID,
                postNumber: parentPostNumber,
                sort: replySort.apiValue,
                page: page
            )
            childPages[parentPostNumber] = page + 1
            let fetched = response.children ?? []
            guard !fetched.isEmpty else { return }
            appendChildren(fetched, toParent: parentPostNumber, in: &nestedRoots)
            await parseContents(for: flatten(fetched))
            comments = buildNestedComments(from: nestedRoots)
        } catch {
            // Leave the affordance in place so the user can retry.
        }
    }

    /// Appends children under the post with `parentNumber`, deduping by id so a
    /// page that overlaps the inlined preview doesn't double up.
    @discardableResult
    private func appendChildren(_ newKids: [TopicPost], toParent parentNumber: Int, in posts: inout [TopicPost]) -> Bool {
        for index in posts.indices {
            if posts[index].postNumber == parentNumber {
                let existing = Set((posts[index].children ?? []).map(\.id))
                posts[index].children = (posts[index].children ?? []) + newKids.filter { !existing.contains($0.id) }
                return true
            }
            if var kids = posts[index].children {
                if appendChildren(newKids, toParent: parentNumber, in: &kids) {
                    posts[index].children = kids
                    return true
                }
            }
        }
        return false
    }

    /// Re-fetches the replies with a new server sort.
    func applySort(_ sort: ReplySort) {
        guard sort != replySort else { return }
        replySort = sort
        comments = []
        isLoading = true
        Task {
            await loadNested(reset: true)
            isLoading = false
        }
    }

    // MARK: Plugin actions

    /// Poll names with a request in flight. Guards against double-taps sending
    /// duplicate votes.
    private(set) var pollsInFlight: Set<String> = []
    private(set) var isLotteryBusy = false
    var pluginErrorText: String?

    func vote(pollName: String, options: [String]) async {
        guard let postID = firstPostID, !pollsInFlight.contains(pollName) else { return }
        pollsInFlight.insert(pollName)
        defer { pollsInFlight.remove(pollName) }

        // Optimistic: the selection and the counts move at once (when the
        // counts are known); the server's answer then replaces them, and a
        // failure puts both back.
        let previousVotes = myPollVotes[pollName]
        let previousPolls = firstPostPolls
        if let index = firstPostPolls.firstIndex(where: { $0.pollName == pollName }) {
            firstPostPolls[index] = Self.applying(options, replacing: previousVotes ?? [], to: firstPostPolls[index])
        }
        myPollVotes[pollName] = options

        do {
            let pollID = previousPolls.first { $0.pollName == pollName }?.id
            let response = try await client.votePoll(postID: postID, pollName: pollName, options: options, pollID: pollID)
            if let poll = response.poll { replacePoll(poll, name: pollName) }
            if let vote = response.vote { myPollVotes[pollName] = vote }
        } catch {
            myPollVotes[pollName] = previousVotes
            firstPostPolls = previousPolls
            pluginErrorText = pollFailureText(error)
        }
    }

    func removeVote(pollName: String) async {
        guard let postID = firstPostID, !pollsInFlight.contains(pollName) else { return }
        pollsInFlight.insert(pollName)
        defer { pollsInFlight.remove(pollName) }

        let previousVotes = myPollVotes[pollName]
        let previousPolls = firstPostPolls
        if let index = firstPostPolls.firstIndex(where: { $0.pollName == pollName }) {
            firstPostPolls[index] = Self.applying([], replacing: previousVotes ?? [], to: firstPostPolls[index])
        }
        myPollVotes[pollName] = []

        do {
            let pollID = previousPolls.first { $0.pollName == pollName }?.id
            let response = try await client.removePollVote(postID: postID, pollName: pollName, pollID: pollID)
            if let poll = response.poll { replacePoll(poll, name: pollName) }
        } catch {
            myPollVotes[pollName] = previousVotes
            firstPostPolls = previousPolls
            pluginErrorText = pollFailureText(error)
        }
    }

    /// Buys tickets. Returns the viewer's new total, or nil when it failed
    /// (the reason is in `pluginErrorText`).
    @discardableResult
    func participateInLottery(quantity: Int, isRandom: Bool) async -> Int? {
        guard let lottery, !isLotteryBusy else { return nil }
        isLotteryBusy = true
        defer { isLotteryBusy = false }

        do {
            let response = try await client.participateInLottery(
                lotteryID: lottery.id,
                quantity: quantity,
                isRandom: isRandom
            )
            if response.success == false {
                pluginErrorText = response.error ?? AppString("参与失败。")
                return nil
            }
            // The endpoint answers with the ticket total only; refetch so the
            // counts and the avatar strip stay truthful.
            await refreshLottery()
            return response.tickets ?? self.lottery?.userTickets
        } catch {
            pluginErrorText = lotteryFailureText(error)
            if case DiscourseError.badResponse(403, _, let code?) = error, code == "members_only" {
                // Our idea of the reader's nodes was stale (or unread): read
                // them again so the bar offers 加入节点 instead of 买票.
                await client.loadMyNodes()
                await refreshLottery()
            }
            if case DiscourseError.badResponse(403, _, let code?) = error, code == "reply_required" {
                // No reply of theirs stands in the topic (never wrote one, or
                // it was removed since): read the lottery again so the bar
                // asks for a reply instead of selling.
                await refreshLottery()
            }
            return nil
        }
    }

    /// The topic's node, by slug, when the directory knows it.
    var topicNodeSlug: String? {
        topicCategoryID.flatMap { NodelocAdapterState.shared.nodeSlug(forID: $0) }
    }

    /// Joins the topic's node so the reader can take part in a members-only
    /// lottery. Returns whether they are in it now.
    @discardableResult
    func joinLotteryNode() async -> Bool {
        guard let categoryID = topicCategoryID, !isLotteryBusy else { return false }
        isLotteryBusy = true
        defer { isLotteryBusy = false }
        do {
            let response = try await client.joinNode(categoryID: categoryID)
            let joined = response.joined ?? true
            NodeMembership.announce(id: categoryID, joined: joined)
            await refreshLottery()
            return joined
        } catch {
            pluginErrorText = lotteryFailureText(error)
            return false
        }
    }

    /// Admins only. Closes the lottery and refunds every ticket.
    func cancelLottery() async {
        guard let lottery, !isLotteryBusy else { return }
        isLotteryBusy = true
        defer { isLotteryBusy = false }
        do {
            try await client.cancelLottery(lotteryID: lottery.id)
            await refreshLottery()
        } catch {
            pluginErrorText = lotteryFailureText(error)
        }
    }

    func lotteryParticipants(offset: Int = 0) async throws -> LotteryParticipantsResponse {
        guard let lottery else { throw DiscourseError.badResponse(404, message: nil, code: "not_found") }
        return try await client.lotteryParticipants(lotteryID: lottery.id, offset: offset)
    }

    /// The server's own words ("升到白银后才能参与这个抽奖") read better than a
    /// generic status line.
    private func lotteryFailureText(_ error: Error) -> String {
        if case DiscourseError.badResponse(_, let message?, _) = error, !message.isEmpty {
            return message
        }
        return failureText(error)
    }

    /// The poll with one voter's choice moved from `old` to `new`. Counts the
    /// server hid (nil) stay hidden: nothing is invented.
    static func applying(_ new: [String], replacing old: [String], to poll: PostPoll) -> PostPoll {
        guard let options = poll.options, options.contains(where: { $0.votes != nil }) else { return poll }
        let removed = Set(old), added = Set(new)
        let moved = options.map { option -> PollOptionResult in
            var votes = option.votes ?? 0
            if removed.contains(option.id) { votes -= 1 }
            if added.contains(option.id) { votes += 1 }
            return PollOptionResult(id: option.id, html: option.html, votes: max(0, votes))
        }
        var voters = poll.voters
        if old.isEmpty, !new.isEmpty { voters = (voters ?? 0) + 1 }
        if !old.isEmpty, new.isEmpty { voters = max(0, (voters ?? 1) - 1) }
        return PostPoll(
            id: poll.id, name: poll.name, type: poll.type, status: poll.status, results: poll.results,
            min: poll.min, max: poll.max, step: poll.step, options: moved, voters: voters,
            close: poll.close, chartType: poll.chartType, title: poll.title, public: poll.public,
            allowChangeVote: poll.allowChangeVote, canClose: poll.canClose, closedAt: poll.closedAt
        )
    }

    /// Closes the poll early, or reopens one closed by hand (author, staff).
    func setPollClosed(pollName: String, closed: Bool) async {
        guard !pollsInFlight.contains(pollName),
              let pollID = firstPostPolls.first(where: { $0.pollName == pollName })?.id else { return }
        pollsInFlight.insert(pollName)
        defer { pollsInFlight.remove(pollName) }
        do {
            let poll = try await client.setPollClosed(pollID: pollID, closed: closed)
            replacePoll(poll, name: pollName)
        } catch {
            pluginErrorText = pollFailureText(error)
        }
    }

    /// The server's own words first（「这个投票投了就不能改投或撤回」）.
    private func pollFailureText(_ error: Error) -> String {
        lotteryFailureText(error)
    }

    /// A public poll's voters by option id; empty when the server won't say.
    func pollVoters(pollName: String) async -> [String: [NLPollVoters.Voter]] {
        guard let pollID = firstPostPolls.first(where: { $0.pollName == pollName })?.id else { return [:] }
        return (try? await client.pollVoters(pollID: pollID)) ?? [:]
    }

    private func replacePoll(_ poll: PostPoll, name: String) {
        if let index = firstPostPolls.firstIndex(where: { $0.pollName == name }) {
            firstPostPolls[index] = poll
        }
    }

    private var hasTrade = false


    /// Fetches the first post's trade when the topic says it has one.
    func refreshTrade() async {
        guard hasTrade, let postID = firstPostID else { trade = nil; return }
        if let fresh = try? await client.postTrade(postID: postID) { trade = fresh }
    }

    func refreshLottery() async {
        guard let current = lottery, let postID = current.postId ?? firstPostID else { return }
        if let fresh = try? await client.lottery(postID: postID, isOwner: current.isOwner ?? false, nodeSlug: topicNodeSlug) {
            lottery = fresh
        }
    }

    private func failureText(_ error: Error) -> String {
        if case DiscourseError.badResponse(let status, _, _) = error {
            switch status {
            case 403: return AppString("没有权限执行该操作。")
            case 422: return AppString("操作被拒绝，可能条件不满足。")
            default: return AppString("操作失败（\(status)）。")
            }
        }
        return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    // MARK: Parsed content

    /// Keyed on the cooked HTML itself, not only the edit version.
    ///
    /// The version alone assumes the server renders one body per post, and it
    /// doesn't: hidden-until-you-log-in sections, per-reader translations and
    /// anything else viewer-dependent all arrive at the *same* version. A
    /// version-keyed entry then hands back the earlier reader's parse, and
    /// because this cache outlives the store, leaving the topic and coming
    /// back doesn't clear it either.
    ///
    /// Hashing the body covers every such case at once rather than naming
    /// them, which is what keeps it correct as the server's rendering changes.
    /// `hashValue` is seeded per process, which is fine: this cache is
    /// in-memory and dies with the process.
    private static func cacheKey(_ post: TopicPost) -> String {
        "\(post.id)-\(post.version ?? 0)-\(post.cooked.hashValue)"
    }

    /// Parsed bodies, shared across `TopicStore` instances.
    ///
    /// This used to be a per-instance dictionary that died with the store, so
    /// backing out of a topic and reopening it re-parsed every post from HTML.
    /// The key already carries the post's edit version, so a stale entry can't
    /// outlive an edit. Bounded because a long session visits many topics.
    @MainActor
    final class ParsedContentCache {
        static let shared = ParsedContentCache()

        private let cache = NSCache<NSString, Box>()

        /// NSCache needs a class type; `PostContent` is a struct.
        final class Box {
            let content: PostContent
            init(_ content: PostContent) { self.content = content }
        }

        private init() {
            cache.countLimit = 600
            NotificationCenter.default.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                Task { @MainActor in self.cache.removeAllObjects() }
            }
        }

        func content(forKey key: String) -> PostContent? {
            cache.object(forKey: key as NSString)?.content
        }

        func insert(_ content: PostContent, forKey key: String) {
            cache.setObject(Box(content), forKey: key as NSString)
        }
    }

    /// Parses every post body concurrently off the main actor and fills the
    /// cache. Doing this in one pass keeps `nestedComments` synchronous.
    /// The first post of a topic that is already on disk, parsed and ready to
    /// draw.
    ///
    /// For the reader's drag preview: the page sliding in used to be a
    /// placeholder every time, which is what still looked like loading on a
    /// *back* swipe — where the post is cached by definition, having just been
    /// read. Reuses `ParsedContentCache`, so a post read this session costs
    /// nothing to render again.
    static func cachedFirstPost(topicID: Int) async -> PostContent? {
        guard let snapshot = TopicSnapshot.load(id: topicID),
              let topic = try? DiscourseClient.decodeTopic(snapshot.data),
              let first = topic.postStream.posts.first
        else { return nil }

        let key = cacheKey(first)
        if let hit = ParsedContentCache.shared.content(forKey: key) { return hit }
        let parsed = await PostHTMLParser.parse(first.cooked)
        ParsedContentCache.shared.insert(parsed, forKey: key)
        return parsed
    }

    private func parseContents(for posts: [TopicPost]) async {
        let pending = posts.filter { contentCache.content(forKey: Self.cacheKey($0)) == nil }
        guard !pending.isEmpty else { return }

        let parsed = await withTaskGroup(of: (String, PostContent).self) { group in
            for post in pending {
                let key = Self.cacheKey(post)
                let html = post.cooked
                group.addTask { (key, await PostHTMLParser.parse(html)) }
            }
            var results: [String: PostContent] = [:]
            for await (key, value) in group { results[key] = value }
            return results
        }
        for (key, value) in parsed { contentCache.insert(value, forKey: key) }
    }

    private func parsedContent(for post: TopicPost) -> PostContent {
        if let cached = contentCache.content(forKey: Self.cacheKey(post)) { return cached }
        // Fallback for posts that arrived outside `parseContents`.
        let parsed = PostHTMLParser.parseSync(post.cooked)
        contentCache.insert(parsed, forKey: Self.cacheKey(post))
        return parsed
    }

    func loadMoreComments(topicID: Int) async {
        guard self.topicID == topicID, nestedHasMore, !isLoadingMore else { return }
        await loadNested(reset: false)
    }

    /// DFS-flattens the server nested tree into rows, using each post's own
    /// `children` (server order — already sorted) instead of inferring nesting.
    private func buildNestedComments(from roots: [TopicPost]) -> [PostComment] {
        var result: [PostComment] = []

        func append(_ post: TopicPost, parent: TopicPost?, depth: Int, isLast: Bool, trails: [Bool], groupID: Int) {
            let kids = post.children ?? []
            // Worked out ahead of the initializer, each with its type spelled
            // out, so a mistake in the call is reported as that mistake. With
            // every `??`, closure and comparison inline, a wrong argument label
            // came back only as "unable to type-check this expression in
            // reasonable time".
            let author: String = post.username ?? ""
            let postNumber: Int = post.postNumber ?? 0
            let avatarURL: URL? = post.avatarTemplate.flatMap { client.avatarURL(template: $0, size: 80) }
            let deletedByModerator: Bool = post.deletedByKind == "moderator"
            // Revealing replaces the placeholder with the real reply.
            let isIgnoredPlaceholder: Bool = (post.ignoredPostPlaceholder ?? false)
                && revealedContent[post.id] == nil
            let isAcceptedAnswer: Bool = acceptedAnswerPostID == post.id
            let editCount: Int = max(0, (post.version ?? 1) - 1)
            result.append(
                PostComment(
                    id: post.id,
                    author: author,
                    authorName: post.name,
                    time: DiscourseFormat.relative(post.createdAt),
                    content: displayContent(for: post),
                    redEnvelopeClaim: redEnvelopeClaim(for: post),
                    votes: post.likeCount,
                    postNumber: postNumber,
                    replyToPostNumber: post.replyToPostNumber,
                    parentAuthor: quotedParentAuthor(for: parent),
                    parentText: quotedParentText(for: parent),
                    avatarURL: avatarURL,
                    nestingDepth: min(depth, 8),
                    isLastSibling: isLast,
                    ancestorTrails: trails,
                    hasChildren: !kids.isEmpty,
                    groupID: groupID,
                    authorTitle: post.userTitle,
                    flairURL: Self.flairImageURL(post.flairUrl),
                    nodeFlair: post.nodeFlair,
                    isLiked: post.likedByMe,
                    reactions: post.reactions ?? [],
                    voteScore: post.voteScore,
                    voteDirection: Self.direction(for: post),
                    canVoteDown: post.canVoteDown ?? false,
                    mobileSource: post.mobileSource,
                    postedVia: post.postedVia,
                    isPinned: pinnedPostIDs.contains(post.id),
                    isDeletedPlaceholder: post.deletedPostPlaceholder ?? false,
                    deletedByModerator: deletedByModerator,
                    deleteReason: post.deleteReason,
                    isIgnoredPlaceholder: isIgnoredPlaceholder,
                    isRevealing: revealingPostIDs.contains(post.id),
                    canRecover: post.canRecover ?? false,
                    canEdit: post.canEdit ?? false,
                    canDelete: post.canDelete ?? false,
                    isMine: post.yours ?? false,
                    isAcceptedAnswer: isAcceptedAnswer,
                    reportCount: post.reportCount,
                    editCount: editCount
                )
            )
            result[result.count - 1].hidden = hiddenState(for: post)
            result[result.count - 1].actionCode = post.actionCode
            result[result.count - 1].canViewDeleted = post.canViewDeleted ?? false
            result[result.count - 1].deletedTime = post.deletedPostPlaceholder == true ? DiscourseFormat.relative(post.deletedAt) : ""
            result[result.count - 1].translation = translation(for: post)
            let nextTrails = trails + [!isLast]
            let last = kids.count - 1
            for (index, kid) in kids.enumerated() {
                append(kid, parent: post, depth: depth + 1, isLast: index == last, trails: nextTrails, groupID: groupID)
            }

            // Actionable when direct replies remain unloaded; the count shown
            // is the whole subtree (matching the web's "N 条回复").
            let directRemaining = (post.directReplyCount ?? 0) - kids.count
            let subtreeRemaining = (post.totalDescendantCount ?? post.directReplyCount ?? 0)
                - subtreeCount(kids)
            if directRemaining > 0, subtreeRemaining > 0, let parentNumber = post.postNumber {
                result.append(
                    PostComment(
                        id: -post.id,
                        author: "",
                        time: "",
                        content: .empty,
                        votes: 0,
                        nestingDepth: min(depth + 1, 8),
                        ancestorTrails: nextTrails,
                        groupID: groupID,
                        isLoadMore: true,
                        loadMoreParent: parentNumber,
                        loadMoreRemaining: subtreeRemaining
                    )
                )
            }
        }

        let lastRoot = roots.count - 1
        for (index, root) in roots.enumerated() {
            append(root, parent: nil, depth: 0, isLast: index == lastRoot, trails: [], groupID: root.postNumber ?? root.id)
        }
        return result
    }

    /// Total posts under these nodes, counted recursively.
    private func subtreeCount(_ posts: [TopicPost]) -> Int {
        posts.reduce(0) { $0 + 1 + subtreeCount($1.children ?? []) }
    }

    private func flatten(_ posts: [TopicPost]) -> [TopicPost] {
        var out: [TopicPost] = []
        func walk(_ post: TopicPost) {
            out.append(post)
            (post.children ?? []).forEach(walk)
        }
        posts.forEach(walk)
        return out
    }

    /// Toggles the like on the topic's first post (like ↔ unlike), optimistically
    /// updating the count. No-op for guests.
    func toggleFirstPostLike() async {
        guard DiscourseAuth.shared.isAuthenticated, let id = firstPostID else { return }
        let wasLiked = firstPostLikedByMe
        firstPostLikedByMe.toggle()
        firstPostLikeCount += wasLiked ? -1 : 1
        do {
            if wasLiked { try await client.unlikePost(id: id) }
            else { try await client.likePost(id: id) }
        } catch {
            firstPostLikedByMe = wasLiked
            firstPostLikeCount += wasLiked ? 1 : -1
            ToastCenter.shared.showError(error)
        }
    }

    /// Posts a reply and reloads the thread. Returns true on success.
    /// Posts a reply and reloads the thread. Returns the new reply's post number
    /// on success (so the reader can scroll to it), or nil on failure.
    func submitReply(_ raw: String, topicID: Int, replyToPostNumber: Int? = nil) async -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard DiscourseAuth.shared.isAuthenticated, !trimmed.isEmpty else { return nil }
        isSubmitting = true
        defer { isSubmitting = false }
        do {
            let created = try await client.reply(topicID: topicID, raw: trimmed, replyToPostNumber: replyToPostNumber)
            lastReplyHeld = created.held == true
            if lastReplyHeld, let id = created.id {
                // Not published yet: say so, and mark the row as waiting.
                heldPostIDs.insert(id)
                ToastCenter.shared.show(AppString("已提交，审核通过后显示"))
            }
            if let id = created.id {
                await insertPostedReply(
                    id: id,
                    topicID: topicID,
                    replyToPostNumber: replyToPostNumber
                )
            }
            return created.postNumber
        } catch {
            // Not a member yet and the page didn't know: the reader is asked
            // to join, with the draft kept, rather than told it failed.
            if (error as? DiscourseError)?.serverCode == "members_only", let slug = topicNodeSlug {
                canReplyHere = false
                replyGate = .joinNode(slug: slug)
                return nil
            }
            ToastCenter.shared.showError(error)
            return nil
        }
    }

    /// Splices a just-posted reply into the thread already on screen, instead of
    /// re-fetching it.
    ///
    /// Re-fetching was the whole problem. Every earlier version of this — `load`
    /// from page 0, then all loaded pages — replaced the entire row array under
    /// a `LazyVStack` the reader was scrolled deep into. The rows come back in
    /// server sort order, so on a busy topic (or any `top` sort) plenty of them
    /// move; the offset that was valid before the swap points nowhere after it,
    /// and the page renders blank. It got worse the more replies a topic had,
    /// because that is when the offset is furthest from anything still present.
    ///
    /// This is what other clients do: the reply you just wrote is one row, so
    /// insert one row. Every existing row keeps its identity and position, which
    /// makes the change a single insertion for SwiftUI to diff and leaves the
    /// scroll offset meaning what it meant a moment ago.
    private func insertPostedReply(
        id: Int,
        topicID: Int,
        replyToPostNumber: Int?
    ) async {
        // The count is known without asking, and the red envelope isn't: a reply
        // claims one, so the banner's remaining count moves.
        totalReplyCount += 1
        await refreshRedEnvelope(topicID: topicID)
        // 回复后才能参与: this reply is what the lottery was waiting for, so
        // ask the server again and let the bar go back to 买票.
        if lottery?.replyRequired == true, lottery?.viewerReplied != true {
            await refreshLottery()
        }

        // Shares the insertion path with replies that arrive over the bus —
        // the placement rules are the same and were duplicated before.
        // `totalReplyCount` is incremented there, so it is undone here to
        // avoid counting this reply twice.
        totalReplyCount -= 1
        await insertFetchedReplies(ids: [id], topicID: topicID)
    }

    /// Re-reads the envelope. Keeps what is on screen when it can't: the
    /// banner going away would say the envelope is gone.
    private func refreshRedEnvelope(topicID: Int) async {
        guard redEnvelope != nil, let fresh = try? await client.redEnvelope(topicID: topicID) else { return }
        redEnvelope = fresh
    }

    /// What this reply won. The reply tree's endpoint doesn't say, so it is
    /// looked up in the envelope's own list.
    private func redEnvelopeClaim(for post: TopicPost) -> RedEnvelopeClaim? {
        post.redEnvelopeClaim ?? redEnvelope?.claims?.first { $0.postId == post.id }
    }

    /// Subscribes to the topic's own bus channel, so new replies announce
    /// themselves instead of being discovered by polling.
    func startLiveUpdates(topicID: Int) {
        guard liveTopicID != topicID else { return }
        liveTopicID = topicID
        bus.subscribe(channels: ["/topic/\(topicID)"]) { [weak self] event in
            Task { @MainActor in
                self?.handleTopicEvent(event)
            }
        }
    }

    /// Pull-to-refresh on the reader.
    ///
    /// `load` short-circuits for the topic already on screen, so the marker has
    /// to be cleared first — the same two steps `blockAuthor` takes.
    /// The reload folds in anything the live-update pill was holding, so
    /// the count goes with it.
    func refresh() async {
        guard let id = loadedID ?? topicID else { return }
        loadedID = nil
        pendingUpdateIDs = []
        await load(topicID: id)
    }

    func stopLiveUpdates() {
        bus.stop()
        liveTopicID = nil
        pendingUpdateIDs = []
    }

    /// Notes a newly created reply.
    ///
    /// Only `created`. Edits, likes and rebakes also come down this channel and
    /// none of them is something to interrupt a reader for; if the payload
    /// isn't shaped as expected nothing happens, which is the right failure —
    /// a missing pill is invisible, a wrong one is a lie.
    private func handleTopicEvent(_ event: MessageBusEvent) {
        guard let payload = event.payload,
              let root = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              root["type"] as? String == "created",
              let id = root["id"] as? Int
        else { return }

        // Already on screen — most often this reader's own reply, which
        // `insertPostedReply` has already placed.
        guard !isLoaded(postID: id), !pendingUpdateIDs.contains(id) else { return }

        // The reader's own reply isn't news to them. One being sent from here
        // is placed by `insertPostedReply`; one written elsewhere (the web,
        // another device) just goes in.
        if let author = NodelocAdapterState.shared.post(id)?.author,
           let me = DiscourseAuth.shared.username,
           author.caseInsensitiveCompare(me) == .orderedSame {
            guard !isSubmitting, let topicID else { return }
            Task { await insertFetchedReplies(ids: [id], topicID: topicID) }
            return
        }
        pendingUpdateIDs.append(id)
    }

    private func isLoaded(postID: Int) -> Bool {
        if firstPostID == postID { return true }
        return flatten(nestedRoots).contains { $0.id == postID }
    }

    /// Shows the replies the pill has been counting.
    func loadPendingUpdates() async {
        guard let topicID, !pendingUpdateIDs.isEmpty else { return }
        let ids = pendingUpdateIDs
        // Cleared first: the pill should stop offering work already in flight.
        pendingUpdateIDs = []
        // Their authors may have claimed from the envelope.
        await refreshRedEnvelope(topicID: topicID)
        await insertFetchedReplies(ids: ids, topicID: topicID)
    }

    /// Fetches replies by id and threads them in, leaving everything already
    /// on screen where it is.
    ///
    /// The server's own rows — cooked body, avatar and 小尾巴 included — rather
    /// than anything assembled here, and one request for the batch.
    private func insertFetchedReplies(ids: [Int], topicID: Int) async {
        guard let response = try? await client.topicPosts(topicID: topicID, postIDs: ids) else { return }
        // Skips anything already threaded in. The bus can announce this
        // reader's own reply before `insertPostedReply` places it, which left
        // the id in the pill and a second tap on it added the row twice.
        var posts = response.postStream.posts.filter { ids.contains($0.id) && !isLoaded(postID: $0.id) }
        pendingUpdateIDs.removeAll { ids.contains($0) }
        guard !posts.isEmpty else { return }

        await parseContents(for: posts)
        // Again: another insertion may have placed one during the parse.
        posts.removeAll { isLoaded(postID: $0.id) }

        // Oldest first, so a reply whose parent is also new finds it already
        // attached rather than landing at the root.
        for post in posts.sorted(by: { ($0.postNumber ?? 0) < ($1.postNumber ?? 0) }) {
            let parentNumber = post.replyToPostNumber.flatMap { $0 > 1 ? $0 : nil }
            if let parentNumber, attach(post, under: parentNumber, in: &nestedRoots) {
                continue
            }
            if replySort == .newest {
                nestedRoots.insert(post, at: 0)
            } else {
                nestedRoots.append(post)
            }
        }

        totalReplyCount += posts.count
        comments = buildNestedComments(from: nestedRoots)
    }

    /// Hangs a reply off its parent, wherever that parent sits in the tree.
    /// Returns whether it found one — a reply written from a visible row always
    /// has its parent loaded, but a caller shouldn't have to assume that.
    private func attach(
        _ post: TopicPost,
        under parentNumber: Int,
        in nodes: inout [TopicPost]
    ) -> Bool {
        for index in nodes.indices {
            if nodes[index].postNumber == parentNumber {
                var children = nodes[index].children ?? []
                children.append(post)
                nodes[index].children = children
                return true
            }
            var children = nodes[index].children ?? []
            if !children.isEmpty, attach(post, under: parentNumber, in: &children) {
                nodes[index].children = children
                return true
            }
        }
        return false
    }

    /// Where a post's vote stands, as the server reports it.
    ///
    /// Not inferred any more: since a vote became a reaction, a downvote is a
    /// reaction excluded from likes, so `likedByMe` is false for it and the old
    /// derivation read every downvote as no vote at all. The fallback only
    /// covers a payload with no `vote_direction`, where a like is still an
    /// upvote.
    private static func direction(for post: TopicPost) -> VoteDirection {
        post.voteDirection ?? (post.likedByMe ? .up : .none)
    }

    /// Casts or retracts a vote on any post in this topic, OP included.
    ///
    /// Applied locally first, then reconciled from the server's own numbers
    /// rather than by arithmetic: switching from down to up moves the score by
    /// two, and the plugin already knows that.
    func vote(_ direction: VoteDirection, postID: Int, reaction: String? = nil) async {
        guard let topicID else { return }
        let isFirstPost = postID == firstPostID
        if isFirstPost {
            guard Self.canCastVote(direction, canVoteUp: firstPostCanVoteUp, canVoteDown: firstPostCanVoteDown) else { return }
        } else if let index = comments.firstIndex(where: { $0.id == postID }) {
            guard Self.canCastVote(
                direction,
                canVoteUp: comments[index].canVoteUp,
                canVoteDown: comments[index].canVoteDown
            ) else { return }
        }

        // Optimistic.
        if isFirstPost {
            firstPostVoteScore = Self.appliedScore(direction, from: firstPostVoteDirection, to: firstPostVoteScore)
            firstPostVoteCount = Self.appliedCount(direction, from: firstPostVoteDirection, to: firstPostVoteCount)
            firstPostVoteDirection = direction
            firstPostLikedByMe = direction == .up
        } else if let index = comments.firstIndex(where: { $0.id == postID }) {
            comments[index].voteScore = Self.appliedScore(
                direction,
                from: comments[index].voteDirection,
                to: comments[index].voteScore
            )
            comments[index].voteCount = Self.appliedCount(
                direction,
                from: comments[index].voteDirection,
                to: comments[index].voteCount
            )
            comments[index].voteDirection = direction
            comments[index].isLiked = direction == .up
        }

        do {
            try await client.castVote(postID: postID, direction: direction, reaction: reaction)
            // Re-read the one post so the score is the server's.
            if isFirstPost {
                if let response = try? await client.topicPosts(topicID: topicID, postIDs: [postID]),
                   let post = response.postStream.posts.first {
                    firstPostVoteScore = post.voteScore
                    firstPostVoteCount = post.voteCount
                    firstPostVoteDirection = Self.direction(for: post)
                    firstPostCanVoteUp = post.canVoteUp ?? true
                    firstPostCanVoteDown = post.canVoteDown ?? false
                    firstPostLikedByMe = post.likedByMe
                    firstPostLikeCount = post.likeCount
                    // A vote is a reaction, so the summary moves with it.
                    firstPostReactions = post.reactions ?? []
                }
            } else {
                await replacePost(id: postID, topicID: topicID)
            }
        } catch {
            ToastCenter.shared.showError(error)
            // Put the row back the way the server last described it.
            if isFirstPost {
                if let response = try? await client.topicPosts(topicID: topicID, postIDs: [postID]),
                   let post = response.postStream.posts.first {
                    firstPostVoteScore = post.voteScore
                    firstPostVoteCount = post.voteCount
                    firstPostVoteDirection = Self.direction(for: post)
                    firstPostCanVoteUp = post.canVoteUp ?? true
                    firstPostCanVoteDown = post.canVoteDown ?? false
                    firstPostLikedByMe = post.likedByMe
                    firstPostLikeCount = post.likeCount
                    firstPostReactions = post.reactions ?? []
                }
            } else {
                await replacePost(id: postID, topicID: topicID)
            }
        }
    }

    private static func appliedScore(_ target: VoteDirection, from current: VoteDirection, to score: Int?) -> Int? {
        guard let score else { return nil }
        return score + scoreWeight(target) - scoreWeight(current)
    }

    private static func appliedCount(_ target: VoteDirection, from current: VoteDirection, to count: Int?) -> Int? {
        guard let count else { return nil }
        return count + votePresence(target) - votePresence(current)
    }

    private static func canCastVote(_ direction: VoteDirection, canVoteUp: Bool, canVoteDown: Bool) -> Bool {
        guard canVoteUp else { return false }
        return direction != .down || canVoteDown
    }

    private static func scoreWeight(_ direction: VoteDirection) -> Int {
        switch direction {
        case .up: return 1
        case .down: return -1
        case .none: return 0
        }
    }

    private static func votePresence(_ direction: VoteDirection) -> Int {
        direction == .none ? 0 : 1
    }

    /// The canonical URL for this topic.
    func url(forTopicID id: Int) -> URL {
        guard let topicSlug, !topicSlug.isEmpty else {
            return DiscourseConfig.baseURL.appending(path: "t/\(id)")
        }
        return DiscourseConfig.baseURL.appending(path: "t/\(topicSlug)/\(id)")
    }

    /// The design for one title, if the plugin has one.
    func titleStyle(for title: String?) -> TitleStyle? {
        guard let title else { return nil }
        return titleStyles[title.trimmingCharacters(in: .whitespacesAndNewlines)]
    }

    /// Looks up the styles for titles this topic actually shows, skipping any
    /// already resolved. `TitleStyleCatalog` caches the whole set after its
    /// first load, so this is one await and no request on later topics.
    ///
    /// The v1 backend sends each post's style with it (`author_title_style`),
    /// which wins; the catalog only fills titles that came without one.
    private func resolveTitleStyles(for posts: [TopicPost]) async {
        var resolved = titleStyles
        for post in posts {
            guard let title = post.userTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
                  let style = TitleStyle(color: post.userTitleColor, effect: post.userTitleEffect)
            else { continue }
            if resolved[title] != style { await TitleStyleCatalog.shared.remember(style, forTitle: title) }
            resolved[title] = style
        }
        let pending = Set(
            posts.compactMap(\.userTitle)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && resolved[$0] == nil }
        )
        guard !pending.isEmpty else {
            if resolved != titleStyles { titleStyles = resolved }
            return
        }

        for title in pending {
            if let style = await TitleStyleCatalog.shared.style(forTitle: title) {
                resolved[title] = style
            }
        }
        titleStyles = resolved
    }

    // MARK: Editing & moderation

    /// The markdown behind a post, for the editor to start from.
    func rawBody(postID: Int) async -> String? {
        (try? await client.postRaw(id: postID))?.raw
    }

    /// Saves an edited body. Refetches just that post so the rendered version
    /// on screen is the server's, not a local guess at how it cooks.
    func saveEdit(postID: Int, raw: String) async -> Bool {
        guard let topicID else { return false }
        // Read before the edit: an author's edit to a rule-hidden post goes
        // back to the AI, and the reply says so instead of "saved".
        let rejudges = postID == firstPostID
            ? firstPostHidden?.rejudge == true
            : comments.first { $0.id == postID }?.hidden?.rejudge == true
        do {
            try await client.updatePost(id: postID, raw: raw)
            if postID == firstPostID {
                if let response = try? await client.topicPosts(topicID: topicID, postIDs: [postID]),
                   let post = response.postStream.posts.first {
                    await parseContents(for: [post])
                    firstPostRecord = post
                    refreshFirstPost()
                }
            } else {
                await replacePost(id: postID, topicID: topicID)
            }
            // The new text is on screen; only a re-judge needs saying.
            if rejudges { ToastCenter.shared.show(AppString("已提交重新判定，通过后会自动恢复显示")) }
            return true
        } catch {
            ToastCenter.shared.showError(error)
            return false
        }
    }

    /// A post's edit history for 编辑历史, oldest first.
    func revisions(postID: Int) async throws -> [NLRevision] {
        try await client.postRevisions(postID: postID)
    }

    /// Rolls a post back to an earlier revision, then reloads it the way a
    /// save does. The server writes the old text as a new revision, so the
    /// history only ever grows.
    func restoreRevision(postID: Int, number: Int) async -> Bool {
        guard let topicID else { return false }
        do {
            try await client.restoreRevision(postID: postID, number: number)
            if postID == firstPostID {
                if let response = try? await client.topicPosts(topicID: topicID, postIDs: [postID]),
                   let post = response.postStream.posts.first {
                    await parseContents(for: [post])
                    firstPostRecord = post
                    refreshFirstPost()
                    firstPostEditCount = max(0, (post.version ?? 1) - 1)
                }
            } else {
                await replacePost(id: postID, topicID: topicID)
            }
            ToastCenter.shared.show(AppString("已回滚到 v\(number)"))
            return true
        } catch {
            ToastCenter.shared.showError(error)
            return false
        }
    }

    /// Removes a reply from the thread. Deleting the OP deletes the topic, so
    /// that is a separate action with its own confirmation.
    func deletePost(id: Int) async -> Bool {
        do {
            try await client.deletePost(id: id)
            // Dropped locally rather than refetched: the row is gone either
            // way, and a refetch would rebuild the whole list under the
            // reader's scroll position.
            remove(postID: id, from: &nestedRoots)
            comments = buildNestedComments(from: nestedRoots)
            totalReplyCount = max(0, totalReplyCount - 1)
            return true
        } catch {
            ToastCenter.shared.showError(error)
            return false
        }
    }

    /// Undeletes a reply staff had deleted. Offered only where the server said
    /// `can_recover`, and the row is re-fetched afterwards so it stops being a
    /// placeholder — one post, spliced in place, so nobody's scroll moves.
    func recoverPost(id: Int) async {
        guard let topicID else { return }
        do {
            try await client.recoverPost(id: id)
            revealedContent[id] = nil
            await replacePost(id: id, topicID: topicID)
            totalReplyCount += 1
        } catch {
            ToastCenter.shared.showError(error)
        }
    }

    /// Fetches back the body of a reply whose author this viewer ignores. The
    /// nested view sends `cooked: ""` for those; `/posts/{id}/cooked.json` is
    /// where the web's own reveal button gets it from.
    func revealIgnored(postID: Int) async {
        guard revealedContent[postID] == nil, !revealingPostIDs.contains(postID) else { return }
        revealingPostIDs.insert(postID)
        defer {
            revealingPostIDs.remove(postID)
            comments = buildNestedComments(from: nestedRoots)
        }
        do {
            let response = try await client.postCooked(id: postID)
            revealedContent[postID] = await PostHTMLParser.parse(response.cooked)
        } catch {
            ToastCenter.shared.showError(error)
        }
    }

    /// Fetches what a deleted reply said, for the node's managers. The reply
    /// tree never carries it, for anyone; the topic's own endpoint does.
    /// Returns whether there is something to show.
    func revealDeleted(postID: Int) async -> Bool {
        if revealedContent[postID] != nil { return true }
        guard !revealingPostIDs.contains(postID) else { return false }
        revealingPostIDs.insert(postID)
        comments = buildNestedComments(from: nestedRoots)
        defer {
            revealingPostIDs.remove(postID)
            comments = buildNestedComments(from: nestedRoots)
        }
        guard let cooked = try? await client.postCooked(id: postID).cooked, !cooked.isEmpty else {
            ToastCenter.shared.show(AppString("无法读取正文，请稍后重试"))
            return false
        }
        revealedContent[postID] = await PostHTMLParser.parse(cooked)
        return true
    }

    func deleteTopic() async -> Bool {
        guard let topicID else { return false }
        do {
            try await client.deleteTopic(id: topicID)
            ToastCenter.shared.show(AppString("主题已删除"))
            return true
        } catch {
            ToastCenter.shared.showError(error)
            return false
        }
    }

    /// 关闭 / 重新开放. Applied locally first so the menu's label flips at once.
    /// 设为精华. Staff only; a node moderator never sees the switch.
    func setFeatured(_ on: Bool) async {
        guard let topicID else { return }
        isTopicFeatured = on
        do {
            try await client.setTopicFeatured(topicID: topicID, featured: on)
            ToastCenter.shared.show(on ? AppString("已设为精华") : AppString("已取消精华"))
        } catch {
            isTopicFeatured = !on
            ToastCenter.shared.showError(error)
        }
    }

    /// 移动到其他节点, then reload so the pill and permissions follow it.
    func move(toNode slug: String, reason: String, note: String) async -> Bool {
        guard let topicID else { return false }
        do {
            try await client.moveTopic(topicID: topicID, toNode: slug, reason: reason, note: note)
            ToastCenter.shared.show(AppString("已移动到 n/\(slug)"))
            await load(topicID: topicID)
            return true
        } catch {
            ToastCenter.shared.showError(error)
            return false
        }
    }

    func toggleClosed() async {
        guard let topicID else { return }
        let target = !isTopicClosed
        isTopicClosed = target
        do {
            try await client.setTopicStatus(id: topicID, status: "closed", enabled: target)
            ToastCenter.shared.show(target ? AppString("主题已关闭") : AppString("主题已重新开放"))
        } catch {
            isTopicClosed = !target
            ToastCenter.shared.showError(error)
        }
    }

    /// Pins the topic, to its node or to every list.
    ///
    /// `until` is open-ended when omitted, matching the web modal's empty date
    /// field. A global pin is a different *status*, not a flag on the same one,
    /// because the server reads the status name to decide `pinned_globally`.
    func pinTopic(globally: Bool, until: Date?) async {
        guard let topicID else { return }
        let previous = (isTopicPinned, isTopicPinnedGlobally, topicPinnedUntil)
        isTopicPinned = true
        isTopicPinnedGlobally = globally
        topicPinnedUntil = until
        // Pinning afresh also revives it for a reader who had cleared the old
        // pin: `cleared_pinned_at` is compared against `pinned_at`, which just
        // moved to now.
        isPinClearedForMe = false
        do {
            try await client.setTopicStatus(
                id: topicID,
                status: globally ? "pinned_globally" : "pinned",
                enabled: true,
                until: until
            )
            ToastCenter.shared.show(globally ? AppString("已全站置顶") : AppString("已在节点内置顶"))
        } catch {
            (isTopicPinned, isTopicPinnedGlobally, topicPinnedUntil) = previous
            ToastCenter.shared.showError(error)
        }
    }

    /// Removes the pin for everyone. `update_pinned` clears `pinned_globally`
    /// along with `pinned_at`, so the plain "pinned" status undoes a global pin
    /// too — the same single call the web's unpin button makes.
    func unpinTopic() async {
        guard let topicID else { return }
        let previous = (isTopicPinned, isTopicPinnedGlobally, topicPinnedUntil)
        isTopicPinned = false
        isTopicPinnedGlobally = false
        topicPinnedUntil = nil
        do {
            try await client.setTopicStatus(id: topicID, status: "pinned", enabled: false)
            ToastCenter.shared.show(AppString("已取消置顶"))
        } catch {
            (isTopicPinned, isTopicPinnedGlobally, topicPinnedUntil) = previous
            ToastCenter.shared.showError(error)
        }
    }

    /// Hides or restores the pin for the current reader alone. Needs no
    /// permission beyond being able to see the topic.
    func setPinClearedForMe(_ cleared: Bool) async {
        guard let topicID else { return }
        isPinClearedForMe = cleared
        do {
            if cleared {
                try await client.clearTopicPin(id: topicID)
            } else {
                try await client.reTopicPin(id: topicID)
            }
            ToastCenter.shared.show(cleared ? AppString("已对我取消置顶") : AppString("已恢复置顶"))
        } catch {
            isPinClearedForMe = !cleared
            ToastCenter.shared.showError(error)
        }
    }

    /// 横幅: floats above every page until each reader dismisses it. Only one
    /// exists site-wide, so setting a new banner replaces the old one.
    func toggleBanner() async {
        guard let topicID else { return }
        let target = !isTopicBanner
        isTopicBanner = target
        do {
            if target {
                try await client.makeTopicBanner(id: topicID)
            } else {
                try await client.removeTopicBanner(id: topicID)
            }
            ToastCenter.shared.show(target ? AppString("已设为横幅主题") : AppString("已取消横幅"))
        } catch {
            isTopicBanner = !target
            ToastCenter.shared.showError(error)
        }
    }

    /// How full the featured slots are, for the 置顶 sheet's counts. Failure is
    /// silent: the counts are advisory, and the buttons work without them.
    func featureStats() async -> TopicFeatureStats? {
        try? await client.topicFeatureStats(categoryID: topicCategoryID)
    }

    /// Re-reads one reply and swaps it in place, keeping every other row's
    /// identity — the same reason posting splices instead of refetching.
    private func replacePost(id: Int, topicID: Int) async {
        guard let response = try? await client.topicPosts(topicID: topicID, postIDs: [id]),
              let fresh = response.postStream.posts.first(where: { $0.id == id }) else { return }
        await parseContents(for: [fresh])
        _ = replace(fresh, in: &nestedRoots)
        comments = buildNestedComments(from: nestedRoots)
    }

    private func replace(_ post: TopicPost, in nodes: inout [TopicPost]) -> Bool {
        for index in nodes.indices {
            if nodes[index].id == post.id {
                var updated = post
                // Keep the children already loaded under it; the single-post
                // fetch doesn't carry them.
                updated.children = nodes[index].children
                nodes[index] = updated
                return true
            }
            var children = nodes[index].children ?? []
            if !children.isEmpty, replace(post, in: &children) {
                nodes[index].children = children
                return true
            }
        }
        return false
    }

    private func remove(postID: Int, from nodes: inout [TopicPost]) {
        nodes.removeAll { $0.id == postID }
        for index in nodes.indices {
            var children = nodes[index].children ?? []
            guard !children.isEmpty else { continue }
            remove(postID: postID, from: &children)
            nodes[index].children = children
        }
    }

    /// Pins or unpins a top-level reply. Staff only, and only for a root reply —
    /// the same two conditions the web menu applies before offering it.
    ///
    /// The server answers with the topic's whole pinned set, so this replaces
    /// rather than patches, then hoists the pinned root to the front the way the
    /// site does: a later fetch would have it first anyway.
    func togglePin(postID: Int) async {
        guard let topicID, DiscourseAuth.shared.isStaff else { return }
        guard nestedRoots.contains(where: { $0.id == postID }) else { return }

        do {
            let response = try await client.togglePinnedPost(topicID: topicID, postID: postID)
            pinnedPostIDs = Set(response.pinnedPostIds ?? [])
            if pinnedPostIDs.contains(postID),
               let index = nestedRoots.firstIndex(where: { $0.id == postID }), index > 0 {
                let pinned = nestedRoots.remove(at: index)
                nestedRoots.insert(pinned, at: 0)
            }
            comments = buildNestedComments(from: nestedRoots)
        } catch {
            ToastCenter.shared.showError(error)
        }
    }


    /// The hidden state of a post as this reader may see it.
    func hiddenState(for post: TopicPost) -> PostHiddenState? {
        if heldPostIDs.contains(post.id), post.hidden != false {
            return PostHiddenState(reason: post.hiddenReason ?? "held", note: post.hiddenNote, rejudge: post.rejudge ?? false)
        }
        guard post.hidden == true else { return nil }
        return PostHiddenState(reason: post.hiddenReason, note: post.hiddenNote, rejudge: post.rejudge ?? false)
    }

    /// Accepts a reply as the best answer, or withdraws the current one. Once
    /// a topic has an answer it can only be withdrawn, not re-pointed, so the
    /// caller only ever offers one of the two.
    func toggleAcceptedAnswer(postID: Int) async {
        let withdrawing = acceptedAnswerPostID == postID
        do {
            try await client.acceptAnswer(postID: postID, accepted: !withdrawing)
            let reply = comments.first { $0.id == postID }
            acceptedAnswerPostID = withdrawing ? nil : postID
            acceptedAnswerPostNumber = withdrawing ? nil : reply?.postNumber
            acceptedAnswerUsername = withdrawing ? nil : reply?.author
            acceptedAnswerBy = withdrawing ? nil : "author"
            comments = buildNestedComments(from: nestedRoots)
        } catch {
            ToastCenter.shared.showError(error)
        }
    }

    /// Appeals the removal of this topic's first post. The author gets one
    /// attempt per removal and seven days to take it; the server answers 409
    /// for a second attempt or a late one, which the toast reports as is.
    func appealRemoval(text: String) async -> Bool {
        guard let topicID else { return false }
        do {
            _ = try await client.appealRemoval(topicID: topicID, text: text)
            // Reflect it at once; a reload would also bring the new state, but
            // the button has to stop inviting a second attempt now.
            ToastCenter.shared.show(AppString("申诉已提交，管理人员会处理"))
            await load(topicID: topicID)
            return true
        } catch {
            ToastCenter.shared.showError(error)
            return false
        }
    }

    /// Whether to offer "Accept" on this reply. The server decides who may
    /// accept at all (`canAcceptAnswer`); the cases it answers 422 for are
    /// filtered here so the action never appears where it would fail: the
    /// first post, the reader's own reply, the author's own reply, and a
    /// placeholder. An already-accepted reply keeps the action, as withdraw.
    func canAccept(_ comment: PostComment) -> Bool {
        guard canAcceptAnswer, !comment.isLoadMore, !comment.isPlaceholder else { return false }
        guard comment.postNumber != 1, !comment.isMine else { return false }
        if comment.isAcceptedAnswer { return true }
        guard acceptedAnswerPostID == nil else { return false }
        return comment.author.lowercased() != firstAuthor?.username.lowercased()
    }

    /// Whether this reply can be pinned at all: a root reply, and the viewer is
    /// staff. Nested replies and the OP are never pinnable.
    func canPin(_ comment: PostComment) -> Bool {
        guard DiscourseAuth.shared.isStaff, !comment.isLoadMore else { return false }
        return nestedRoots.contains { $0.id == comment.id }
    }

    /// Toggles the like on a reply (like ↔ unlike), optimistically updating the
    /// row's count so the heart responds immediately.
    func toggleReplyLike(id: Int) async {
        guard DiscourseAuth.shared.isAuthenticated,
              let index = comments.firstIndex(where: { $0.id == id }) else { return }
        let wasLiked = comments[index].isLiked
        comments[index].isLiked.toggle()
        comments[index].votes += wasLiked ? -1 : 1
        do {
            if wasLiked { try await client.unlikePost(id: id) }
            else { try await client.likePost(id: id) }
        } catch {
            guard let now = comments.firstIndex(where: { $0.id == id }) else { return }
            comments[now].isLiked = wasLiked
            comments[now].votes += wasLiked ? 1 : -1
            ToastCenter.shared.showError(error)
        }
    }

    /// 屏蔽作者 — through `BlockedUsersStore`, so the block also hides the
    /// author's rows in every list and tells the moderators about the post
    /// (guideline 1.2). Reloads afterwards so this reader sees it land here
    /// too: the author's replies come back as ignored placeholders instead of
    /// staying on screen until the topic is reopened.
    func blockAuthor(username: String, reportingPostID: Int?) async {
        await BlockedUsersStore.shared.blockAndConfirm(
            username: username,
            reportingPostID: reportingPostID
        )
        if let id = loadedID {
            loadedID = nil
            await load(topicID: id)
        }
    }

    /// 保存书签 — bookmarks a post.
    func bookmark(postID: Int) async throws {
        try await client.bookmark(postID: postID)
    }

    /// Repost — republishes this topic into another node via discourse-community.
    /// Returns whether the repost was held for review.
    @discardableResult
    func repost(topicID: Int, categoryID: Int, title: String) async throws -> Bool {
        let data = try await client.repost(topicID: topicID, categoryID: categoryID, title: title)
        struct Created: Decodable { let held: Bool? }
        let held = (try? NodelocJSON.decode(Created.self, from: data))?.held == true
        if held { ToastCenter.shared.show(AppString("已提交，审核通过后显示")) }
        return held
    }

    /// Discourse's `flair_url` is either an image path/URL or a bare Font
    /// Awesome icon name (e.g. "gem"). Only the former is fetchable — feeding
    /// an icon name to the image loader produced -1002 "unsupported URL"
    /// requests for literally "gem".
    private static func flairImageURL(_ raw: String?) -> URL? {
        guard let raw, raw.hasPrefix("/") || raw.hasPrefix("http") else { return nil }
        return NodeSummaryFactory.resolvedURL(raw)
    }

    private func nestedComments(from posts: [TopicPost]) -> [PostComment] {
        let replies = Array(posts.dropFirst())
        var postsByNumber: [Int: TopicPost] = [:]
        for post in posts {
            if let postNumber = post.postNumber {
                postsByNumber[postNumber] = post
            }
        }
        let replyNumbers = Set(replies.compactMap(\.postNumber))
        var rootReplies: [TopicPost] = []
        var childrenByParent: [Int: [TopicPost]] = [:]

        for post in replies {
            if let parentNumber = post.replyToPostNumber,
               parentNumber != 1,
               replyNumbers.contains(parentNumber) {
                childrenByParent[parentNumber, default: []].append(post)
            } else {
                rootReplies.append(post)
            }
        }

        // Top-level threads follow the chosen sort; replies within a thread
        // always stay chronological so a conversation reads top to bottom.
        rootReplies.sort(by: replySort.rootComparator)
        for parentNumber in childrenByParent.keys {
            childrenByParent[parentNumber]?.sort { ($0.postNumber ?? 0) < ($1.postNumber ?? 0) }
        }

        var result: [PostComment] = []
        var visited = Set<Int>()

        func append(_ post: TopicPost, depth: Int, isLastSibling: Bool, ancestorTrails: [Bool], groupID: Int) {
            guard !visited.contains(post.id) else { return }
            visited.insert(post.id)

            let parent = post.replyToPostNumber.flatMap { postsByNumber[$0] }
            let childPosts = post.postNumber.map { childrenByParent[$0] ?? [] } ?? []
            // Typed locals for the same reason as in `buildNestedComments`.
            let author: String = post.username ?? ""
            let postNumber: Int = post.postNumber ?? 0
            let avatarURL: URL? = post.avatarTemplate.flatMap { client.avatarURL(template: $0, size: 80) }
            let deletedByModerator: Bool = post.deletedByKind == "moderator"
            let isIgnoredPlaceholder: Bool = post.ignoredPostPlaceholder ?? false
            let isAcceptedAnswer: Bool = acceptedAnswerPostID == post.id
            let editCount: Int = max(0, (post.version ?? 1) - 1)
            result.append(
                PostComment(
                    id: post.id,
                    author: author,
                    authorName: post.name,
                    time: DiscourseFormat.relative(post.createdAt),
                    content: displayContent(for: post),
                    redEnvelopeClaim: redEnvelopeClaim(for: post),
                    votes: post.likeCount,
                    postNumber: postNumber,
                    replyToPostNumber: post.replyToPostNumber,
                    parentAuthor: quotedParentAuthor(for: parent),
                    parentText: quotedParentText(for: parent),
                    avatarURL: avatarURL,
                    nestingDepth: min(depth, 8),
                    isLastSibling: isLastSibling,
                    ancestorTrails: ancestorTrails,
                    hasChildren: !childPosts.isEmpty,
                    groupID: groupID,
                    nodeFlair: post.nodeFlair,
                    isLiked: post.likedByMe,
                    reactions: post.reactions ?? [],
                    voteScore: post.voteScore,
                    voteDirection: Self.direction(for: post),
                    canVoteDown: post.canVoteDown ?? false,
                    mobileSource: post.mobileSource,
                    postedVia: post.postedVia,
                    isDeletedPlaceholder: post.deletedPostPlaceholder ?? false,
                    deletedByModerator: deletedByModerator,
                    deleteReason: post.deleteReason,
                    isIgnoredPlaceholder: isIgnoredPlaceholder,
                    isAcceptedAnswer: isAcceptedAnswer,
                    reportCount: post.reportCount,
                    editCount: editCount
                )
            )
            result[result.count - 1].hidden = hiddenState(for: post)
            result[result.count - 1].actionCode = post.actionCode
            result[result.count - 1].canViewDeleted = post.canViewDeleted ?? false
            result[result.count - 1].deletedTime = post.deletedPostPlaceholder == true ? DiscourseFormat.relative(post.deletedAt) : ""
            result[result.count - 1].translation = translation(for: post)

            guard !childPosts.isEmpty else { return }
            let nextTrails = ancestorTrails + [!isLastSibling]
            let lastChildIndex = childPosts.count - 1
            for (index, child) in childPosts.enumerated() {
                append(
                    child,
                    depth: depth + 1,
                    isLastSibling: index == lastChildIndex,
                    ancestorTrails: nextTrails,
                    groupID: groupID
                )
            }
        }

        // Each top-level reply and its descendants are one nest group, keyed by
        // the root reply's post number.
        let lastRootIndex = rootReplies.count - 1
        for (index, root) in rootReplies.enumerated() {
            append(
                root,
                depth: 0,
                isLastSibling: index == lastRootIndex,
                ancestorTrails: [],
                groupID: root.postNumber ?? root.id
            )
        }

        for post in replies where !visited.contains(post.id) {
            append(post, depth: 0, isLastSibling: true, ancestorTrails: [], groupID: post.postNumber ?? post.id)
        }

        return result
    }

    private var remainingPostIDs: [Int] {
        streamPostIDs.filter { !loadedPostIDs.contains($0) }
    }

    private func orderedPosts() -> [TopicPost] {
        guard !streamPostIDs.isEmpty else {
            return allPosts.sorted { ($0.postNumber ?? 0) < ($1.postNumber ?? 0) }
        }

        let postsByID = Dictionary(allPosts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var ordered = streamPostIDs.compactMap { postsByID[$0] }
        let orderedIDs = Set(ordered.map(\.id))
        ordered.append(
            contentsOf: allPosts
                .filter { !orderedIDs.contains($0.id) }
                .sorted { ($0.postNumber ?? 0) < ($1.postNumber ?? 0) }
        )
        return ordered
    }

    private func quotedParentAuthor(for parent: TopicPost?) -> String? {
        guard let parent, parent.postNumber != 1 else { return nil }
        return parent.username
    }

    /// Stays plain text: the quote preview is a single truncated line, and
    /// truncating a parsed block tree correctly is a lot of work for no gain.
    private func quotedParentText(for parent: TopicPost?) -> String? {
        guard let parent, parent.postNumber != 1 else { return nil }
        let text = parsedContent(for: parent).excerpt(limit: 120)
        return text.isEmpty ? nil : text
    }
}
