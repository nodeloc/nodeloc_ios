//
//  AppState.swift
//  nodeloc
//
//  Models, sample data, and observable app state. Mirrors the DCLogic
//  component in design_import/rendered.html.
//

import SwiftUI

// MARK: - Models

struct Post: Identifiable {
    let id: Int
    let node: String
    let avatarLetter: String
    let variant: Int
    let time: String
    let title: String
    let excerpt: String
    let baseVotes: Int
    /// discourse-vote on the topic's first post, which is what a row votes on.
    /// `voteScore` nil means the plugin didn't serialize a score for this row —
    /// draw no control rather than a like count pretending to be one.
    var voteScore: Int? = nil
    var voteCount: Int? = nil
    var voteDirection: VoteDirection = .none
    var canVoteUp: Bool = true
    var canVoteDown: Bool = true
    /// The first post's id, which is what the vote call needs.
    var opPostID: Int? = nil
    /// This user's topic notification level, and whether it's bookmarked — for
    /// the row's 更多操作 sheet.
    var notificationLevel: Int? = nil
    var isBookmarked: Bool = false
    let comments: Int
    let hasImage: Bool
    /// Pinned *for this reader*: false once they dismiss it, which is what the
    /// list serializer's `pinned` already accounts for.
    var pinned: Bool = false
    /// A global pin tops every list, a plain one only its own node — worth
    /// distinguishing on the badge, since the first is site-wide news.
    var pinnedGlobally: Bool = false
    /// New or has-unread-posts for the signed-in user — shows the read dot.
    var isUnread: Bool = false
    /// The reader has opened it before (`last_read_post_number` > 0).
    var isRead: Bool = false
    /// Search results: the title and excerpt with the matched words marked
    /// (`SearchHighlight`). Nil everywhere else.
    var highlightedTitle: String? = nil
    var highlightedExcerpt: String? = nil
    /// Pending reports on this topic, for a reader who can manage its node.
    /// Nil means they can't — not that there are none.
    var reportCount: Int? = nil
    /// The newest review item behind `reportCount`, for 去处理.
    var reviewItemID: Int? = nil
    /// The topic accepted a best answer, so the row carries a "solved" badge.
    var isSolved: Bool = false
    /// The first post is hidden. Only a moderator, one of the node's managers,
    /// or the author in his own list is served such a row at all; it is marked
    /// rather than dropped so they can see it still occupies the list.
    var isHidden: Bool = false
    /// Real topic image (when loaded from Discourse); nil falls back to the hatch placeholder.
    var imageURL: URL? = nil
    /// Real author avatar (when loaded from Discourse); nil falls back to initials.
    var avatarURL: URL? = nil
    /// Discourse username for navigating to the public profile.
    var authorUsername: String? = nil
    var authorName: String? = nil
    /// Feed media previews. Uses Discourse's topic thumbnails when available.
    var media: [PostMedia] = []
    /// Discourse topic tags, shown as badges under the title.
    var tags: [String] = []
    /// First post's video, when the topic has one. Card mode autoplays it.
    var videoURL: URL? = nil
    /// The video's poster, length (seconds) and shape, from `card_media`.
    var videoPosterURL: URL? = nil
    var videoDuration: Double? = nil
    /// Width ÷ height, when the server measured it.
    var videoAspect: CGFloat? = nil
    /// The lottery / poll / red envelope / trade the topic carries, if any.
    var special: TopicSpecial? = nil
    /// The original topic, when this one is a repost: the row draws it as a
    /// card under its own title (`RepostOriginCard`).
    var repost: RepostOrigin? = nil

    /// The topic this row points at. The id-only form redirects to the
    /// canonical slug URL, which is all a repost or a report needs.
    var topicURL: URL {
        DiscourseConfig.baseURL.appending(path: "t/topic/\(id)")
    }

    /// Target for opening the author's public profile from the feed.
    var authorProfileTarget: UserProfileTarget? {
        guard let authorUsername else { return nil }
        let trimmed = authorUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let displayName = authorName == trimmed ? nil : authorName
        return UserProfileTarget(username: trimmed, displayName: displayName, avatarURL: avatarURL)
    }
}

struct PostMedia: Identifiable, Hashable {
    let url: URL
    let width: Int?
    let height: Int?
    /// The same image at several widths, ascending. Empty when the server gave
    /// only one URL. Lets each display site fetch a size that matches how big
    /// it draws, instead of upscaling one middling image everywhere.
    var variants: [ImageVariant] = []
    /// The full-size image, for the viewer; `url` is the card-size one.
    var originalURL: URL? = nil
    /// `#rrggbb` drawn under the image until it loads.
    var placeholderHex: String? = nil

    var id: URL { url }

    /// The smallest variant at least as wide as the target (display points ×
    /// screen scale), so it's crisp without over-fetching. Falls back to the
    /// largest variant, then to `url`. This is the standard responsive-image
    /// choice Reddit/Instagram make from their own multi-resolution sets.
    func bestURL(forWidth pointWidth: CGFloat, scale: CGFloat) -> URL {
        guard !variants.isEmpty, pointWidth > 0 else { return url }
        let targetPx = pointWidth * scale
        return variants.first { CGFloat($0.width) >= targetPx }?.url
            ?? variants.last?.url
            ?? url
    }
}

struct ImageVariant: Hashable {
    let width: Int
    let url: URL
}

func postTransitionID(_ id: Int) -> String {
    "post-transition-\(id)"
}

struct PostComment: Identifiable {
    let id: Int
    let author: String
    /// The author's nickname (`author_name`), nil without one: the header
    /// reads 「昵称 u/用户名」 like the web's post page.
    var authorName: String? = nil
    let time: String
    /// Parsed body. Replies render through the same pipeline as the main post
    /// so quotes and code blocks look identical in both places.
    let content: PostContent
    /// What this reply won, when the topic has a red envelope. The plugin
    /// auto-claims on reply, so this is a result rather than an action.
    let redEnvelopeClaim: RedEnvelopeClaim?
    var votes: Int
    let postNumber: Int
    let replyToPostNumber: Int?
    let parentAuthor: String?
    let parentText: String?
    let avatarURL: URL?
    let nestingDepth: Int
    let isLastSibling: Bool
    let ancestorTrails: [Bool]
    let hasChildren: Bool
    /// The post number of the top-level reply this comment's thread hangs off —
    /// its "nest group". Comments render grouped by this, with a gap between
    /// groups.
    let groupID: Int
    /// When true this row isn't a reply but a "load N more replies" affordance
    /// under `loadMoreParent`.
    let isLoadMore: Bool
    let loadMoreParent: Int
    let loadMoreRemaining: Int
    /// The author's worn title and flair badge icon.
    let authorTitle: String?
    let flairURL: URL?
    /// The author's badge in this topic's node (节点用户标识).
    let nodeFlair: NodeFlair?
    /// Whether the current user has liked this reply — an upvote, in
    /// discourse-vote's terms.
    var isLiked: Bool
    /// The faces this reply collected, for the summary in its action bar.
    let reactions: [PostReaction]
    /// discourse-vote. Nil score means voting doesn't apply to this topic.
    var voteScore: Int?
    var voteCount: Int?
    var voteDirection: VoteDirection
    var canVoteUp: Bool
    var canVoteDown: Bool
    /// The 小尾巴 the author's app reported at posting time, e.g. "iPhone" —
    /// decoration only, since a client asserts its own hardware.
    let mobileSource: String?
    /// The verified device an app sent it from (发帖设备): the phone icon after
    /// the time.
    let postedVia: PostedVia?
    /// Pinned to the top of the thread by staff (discourse-community).
    let isPinned: Bool
    /// The reply is deleted, or its author is on this viewer's ignore list. Its
    /// row still has to exist: the nested view hangs surviving children off it,
    /// and dropping it would orphan them.
    let isDeletedPlaceholder: Bool
    /// A moderator removed it rather than the author, and the reason they gave
    /// if they wrote one. The placeholder says which, like the web does.
    let deletedByModerator: Bool
    let deleteReason: String?
    let isIgnoredPlaceholder: Bool
    /// A reveal request is in flight for this reply.
    let isRevealing: Bool
    /// Staff may undelete it (`can_recover`).
    let canRecover: Bool
    /// Either placeholder state: nothing to read, nothing to act on.
    var isPlaceholder: Bool { isDeletedPlaceholder || isIgnoredPlaceholder }

    /// What the viewer may do to this reply, as the server reported it. A node
    /// moderator has these on their own node's posts and not on others'.
    let canEdit: Bool
    let canDelete: Bool
    let isMine: Bool
    /// This reply is the topic's accepted best answer.
    let isAcceptedAnswer: Bool
    /// Hidden from everyone but its author and the node's managers, and why
    /// (when this reader may know). Nil for a post everyone sees.
    var hidden: PostHiddenState?
    /// The translation note under the body: translated (and which is
    /// showing), a 翻译 offer, or one in flight. Nil for none.
    var translation: PostTranslation? = nil
    /// Set on a status row (「置顶了这个主题」) rather than a reply.
    var actionCode: String? = nil
    /// The reader manages the node, so a deleted reply's body can be read.
    var canViewDeleted = false
    /// When it was deleted, as shown; empty for a reply that wasn't.
    var deletedTime = ""
    /// Pending reports against this reply, for a manager of the node.
    let reportCount: Int?
    /// Times it was edited since publishing (`version - 1`). Above zero, the
    /// reply offers 编辑历史.
    let editCount: Int

    init(
        id: Int,
        author: String,
        authorName: String? = nil,
        time: String,
        content: PostContent,
        redEnvelopeClaim: RedEnvelopeClaim? = nil,
        votes: Int,
        postNumber: Int = 0,
        replyToPostNumber: Int? = nil,
        parentAuthor: String? = nil,
        parentText: String? = nil,
        avatarURL: URL? = nil,
        nestingDepth: Int = 0,
        isLastSibling: Bool = true,
        ancestorTrails: [Bool] = [],
        hasChildren: Bool = false,
        groupID: Int = 0,
        isLoadMore: Bool = false,
        loadMoreParent: Int = 0,
        loadMoreRemaining: Int = 0,
        authorTitle: String? = nil,
        flairURL: URL? = nil,
        nodeFlair: NodeFlair? = nil,
        isLiked: Bool = false,
        reactions: [PostReaction] = [],
        voteScore: Int? = nil,
        voteCount: Int? = nil,
        voteDirection: VoteDirection = .none,
        canVoteUp: Bool = true,
        canVoteDown: Bool = true,
        mobileSource: String? = nil,
        postedVia: PostedVia? = nil,
        isPinned: Bool = false,
        isDeletedPlaceholder: Bool = false,
        deletedByModerator: Bool = false,
        deleteReason: String? = nil,
        isIgnoredPlaceholder: Bool = false,
        isRevealing: Bool = false,
        canRecover: Bool = false,
        canEdit: Bool = false,
        canDelete: Bool = false,
        isMine: Bool = false,
        isAcceptedAnswer: Bool = false,
        reportCount: Int? = nil,
        editCount: Int = 0,
        hidden: PostHiddenState? = nil
    ) {
        self.hidden = hidden
        self.id = id
        self.author = author
        self.authorName = authorName
        self.time = time
        self.content = content
        self.redEnvelopeClaim = redEnvelopeClaim
        self.votes = votes
        self.postNumber = postNumber
        self.replyToPostNumber = replyToPostNumber
        self.parentAuthor = parentAuthor
        self.parentText = parentText
        self.avatarURL = avatarURL
        self.nestingDepth = nestingDepth
        self.isLastSibling = isLastSibling
        self.ancestorTrails = ancestorTrails
        self.hasChildren = hasChildren
        self.groupID = groupID
        self.isLoadMore = isLoadMore
        self.loadMoreParent = loadMoreParent
        self.loadMoreRemaining = loadMoreRemaining
        self.authorTitle = authorTitle
        self.flairURL = flairURL
        self.nodeFlair = nodeFlair
        self.isLiked = isLiked
        self.reactions = reactions
        self.voteScore = voteScore
        self.voteCount = voteCount
        self.voteDirection = voteDirection
        self.canVoteUp = canVoteUp
        self.canVoteDown = canVoteDown
        self.mobileSource = mobileSource
        self.postedVia = postedVia
        self.isPinned = isPinned
        self.isDeletedPlaceholder = isDeletedPlaceholder
        self.deletedByModerator = deletedByModerator
        self.deleteReason = deleteReason
        self.isIgnoredPlaceholder = isIgnoredPlaceholder
        self.isRevealing = isRevealing
        self.canRecover = canRecover
        self.canEdit = canEdit
        self.canDelete = canDelete
        self.isMine = isMine
        self.isAcceptedAnswer = isAcceptedAnswer
        self.reportCount = reportCount
        self.editCount = editCount
    }

    /// Convenience for sample data and previews, where the body is a literal
    /// string rather than parsed HTML.
    init(id: Int, author: String, time: String, text: String, votes: Int) {
        self.init(
            id: id,
            author: author,
            time: time,
            content: PostContent(blocks: [.paragraph([.text(text)])]),
            votes: votes
        )
    }
}

struct UserProfileTarget: Identifiable, Hashable {
    let username: String
    var displayName: String?
    var avatarURL: URL?

    var id: String { username.lowercased() }

    var initial: String {
        let source = displayName?.isEmpty == false ? displayName! : username
        return source.first.map { String($0).uppercased() } ?? "?"
    }
}

struct Chat: Identifiable, Hashable {
    let id: Int
    var name: String
    var letter: String
    let variant: Int
    let lastMsg: String
    let time: String
    var unread: Bool
    var avatarURL: URL? = nil
    /// New messages in the channel, for the row's badge.
    var unreadCount: Int = 0
    var threadUnreadCount: Int = 0
    /// Set when the row is a node's group chat (节点群).
    var node: ChatNodeInfo? = nil
    /// A group chat (群聊), which has a name of its own and no picture.
    var isGroup = false
    /// One other person, rather than a group, a channel or a node's chat.
    var isDirect = false
}

/// The node side of a chat row that is a node's group chat: enough to draw
/// the row and to ask the server for the rest by the node's slug.
struct ChatNodeInfo: Hashable {
    let slug: String
    let colorHex: String
    let logoURL: URL?
    let memberCount: Int?
    /// The reader's notifications for the room: `quiet`, `notify` or `off`.
    var level: String
    /// A quiet room has something new: a gray dot, never a number.
    var hasNew: Bool
    /// Unread messages that @ the reader; a quiet room shows these as "@N".
    var mentionCount: Int

    /// Anything but `notify`: new messages are not counted, only mentions.
    var isQuiet: Bool { level != "notify" }
}

struct ChatThreadListItem: Identifiable, Hashable {
    let id: Int
    let channelID: Int
    let title: String
    let channelName: String
    let excerpt: String
    let time: String
    let replyCount: Int
    let unread: Bool
    let avatarLetter: String
    let variant: Int
    var avatarURL: URL? = nil
}

struct ChatEmojiImage: Identifiable, Hashable {
    let shortcode: String
    let url: URL
    let width: Int?
    let height: Int?

    var id: String { "\(shortcode)-\(url.absoluteString)" }
}

struct ChatContentFragment: Identifiable, Hashable {
    enum Kind: Hashable {
        case text(String)
        case emojiImage(ChatEmojiImage)
        case lineBreak
    }

    let id: String
    let kind: Kind
}

/// The three shapes a chat can take.
///
/// Discourse models the first two the same way — a `DirectMessage` chatable —
/// and only `chatable.group` tells them apart, which is why a group chat used to
/// behave like a one-to-one one and show a single person's profile.
enum ChatChannelKind {
    /// One other person.
    case direct
    /// A direct message with several people in it.
    case groupDirect
    /// A category channel.
    case category

    init(_ channel: ChatChannel) {
        guard channel.isDirectMessage else {
            self = .category
            return
        }
        self = channel.chatable?.group == true ? .groupDirect : .direct
    }

    /// Whether a member list makes sense; a one-to-one chat just has the one
    /// person, and their profile is the more direct answer.
    var hasMemberList: Bool { self != .direct }

    var memberListTitle: String {
        self == .category ? AppString("频道成员") : AppString("群成员")
    }
}

struct ChatSearchResult: Identifiable, Hashable {
    let id: Int
    let chat: Chat
    let message: ChatConversationMessage
    let thread: ChatThreadListItem?
}

/// The message a chat message replies to, as `in_reply_to` carries it.
struct ChatQuotedMessage: Identifiable, Hashable {
    let id: Int
    let authorName: String
    let username: String
    /// One line of the original. Discourse's own `excerpt_for_display`.
    let excerpt: String
}

/// One pinned chat message, as the pinned bar shows it.
struct ChatPinnedMessage: Identifiable, Hashable {
    let id: Int
    let messageID: Int
    let authorName: String
    let excerpt: String
    let pinnedBy: String?
}

/// An emoji tally under a chat bubble.
struct ChatReaction: Identifiable, Hashable {
    /// Bare emoji name, e.g. `heart` or a custom `ac01`.
    let emoji: String
    let count: Int
    /// Whether the current user is one of them — the tap toggles accordingly.
    let reacted: Bool

    var id: String { emoji }
    var shortcode: String { ":\(emoji):" }
}

struct ChatConversationMessage: Identifiable, Hashable {
    /// Where a message is on its way to the server.
    ///
    /// Anything the server sent is `.sent`. The other two belong to rows this
    /// device invented so the transcript could show your message the instant
    /// you pressed send, rather than after a round trip.
    enum Delivery: Hashable {
        case sent
        case sending
        case failed
    }

    let id: Int
    let authorName: String
    let username: String
    let text: String
    let time: String
    let avatarLetter: String
    let variant: Int
    let avatarURL: URL?
    let isMine: Bool
    let thread: ChatThreadListItem?
    /// Set when this message quotes another (`in_reply_to`).
    var replyTo: ChatQuotedMessage?
    /// Emoji tallies, newest server state.
    var reactions: [ChatReaction] = []
    /// Shown as a marker beside the time.
    var isEdited = false
    /// Which flag types the server will take for this message; empty means it
    /// can't be flagged (already flagged, or your own).
    var availableFlags: [String] = []
    /// Whether this reader may edit or delete it. The chat API has no `can_*`
    /// per message, so authorship is the client-side rule and the server is the
    /// real gate — a refusal surfaces as an error.
    var canModify: Bool { isMine }
    /// Something that happened (someone joined, the group was renamed), drawn
    /// as a line of its own rather than as words from its author.
    var isEvent = false
    var content: [ChatContentFragment] = []
    var media: [PostMedia] = []
    /// Video uploads. Separate from `media`, which is images: the two need
    /// different rendering, and lumping them together made a sent clip show up
    /// as a broken picture.
    var videos: [URL] = []
    /// Server-acknowledged unless this row came from the outbox.
    var delivery: Delivery = .sent
    /// The queued item behind an optimistic row, so retrying or discarding it
    /// can find the record on disk. Nil on everything from the server.
    var outboxID: UUID?

    var authorProfileTarget: UserProfileTarget? {
        let trimmedUsername = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUsername.isEmpty, trimmedUsername.lowercased() != "system" else {
            return nil
        }
        let displayName = authorName == trimmedUsername ? nil : authorName
        return UserProfileTarget(username: trimmedUsername, displayName: displayName, avatarURL: avatarURL)
    }
}

enum NotificationKind { case like, comment, message, success, star, system }

struct AppNotification: Identifiable {
    let id: Int
    let kind: NotificationKind
    let name: String
    let text: String
    let time: String
    /// `var` so 全部已读 can clear the rows' dots without refetching.
    var unread: Bool
    /// Where tapping the row goes. Routed through `LinkRouter`, so topics/PMs
    /// open natively and badge/group/chat notifications open in the in-app
    /// browser. `nil` means the row isn't tappable.
    var url: URL? = nil
    /// 版务: about moderating, not about the reader's own social activity.
    var isModeration = false
}

struct PMConversation: Identifiable {
    /// The PM topic id — tapping opens it as a native post detail.
    let id: Int
    let title: String
    let counterpart: String
    let avatarURL: URL?
    let letter: String
    let variant: Int
    let time: String
    var unread: Bool
    /// The thread's last post number, so marking it read can tell the server
    /// *how far* was read rather than just that something was.
    var highestPostNumber: Int = 1
}

struct Community: Identifiable {
    let id: Int
    let name: String
    let letter: String
    let variant: Int
    let members: String
    let desc: String
}

/// One 用户组 chip on a profile.
///
/// The label is localised (see `DiscourseRoleNames`), so the *kind* has to travel
/// with it: colouring by the displayed text worked only while the text was
/// hardcoded English, and would have quietly turned every chip blue the moment
/// it became 管理员 or 活跃用户.
/// One figure in the profile's stats row.
///
/// Same lesson as `ProfileRole` above: which two figures draw in the accent
/// colour used to be decided by `label == "能量" || label == "声望"`, which stops
/// being true the moment the label is translated. `isAccented` carries the
/// intent instead of re-deriving it from the display string.
struct ProfileStat: Identifiable, Hashable {
    let value: String
    let label: String
    let isAccented: Bool

    var id: String { label }

    init(value: String, label: String, isAccented: Bool = false) {
        self.value = value
        self.label = label
        self.isAccented = isAccented
    }

    /// The row in its fixed order, which is also the order the placeholders use.
    ///
    /// `reputation` is the reputation total (`/me/reputation`, or the showcase
    /// for someone else), never the votes-received count from the profile's
    /// `stats`: the two are different numbers, and drawing votes under 声望 made
    /// 我的 disagree with the 声望 page it opens.
    static func row(
        points: String,
        reputation: String,
        topics: String,
        posts: String,
        accountAge: String
    ) -> [ProfileStat] {
        [
            ProfileStat(value: points, label: AppString("能量"), isAccented: true),
            ProfileStat(value: reputation, label: AppString("声望"), isAccented: true),
            ProfileStat(value: topics, label: AppString("主题")),
            ProfileStat(value: posts, label: AppString("回复")),
            ProfileStat(value: accountAge, label: AppString("账户年龄"))
        ]
    }

    /// Shown while the summary endpoint is still in flight.
    static var placeholders: [ProfileStat] {
        row(points: "--", reputation: "--", topics: "--", posts: "--", accountAge: "--")
    }
}

struct ProfileRole: Identifiable, Hashable {
    enum Kind: Hashable {
        case admin
        case moderator
        case trustLevel(Int)
        case guest
    }

    let kind: Kind
    let label: String

    var id: String { "\(kind)-\(label)" }
}

// MARK: - Navigation

enum Tab: Hashable { case home, nodes, search, chat, profile }
enum Overlay: Identifiable { case sidebar, post, compose, search, browseNodes, createNode, notifications, auth
    var id: Int { hashValue }

    /// Tasks opened on top of whatever is showing — they must appear over a
    /// pushed page or cover, not in `MainView` underneath it. The rest
    /// (drawer, node square) belong to the root tabs.
    var presentsFromTopHost: Bool {
        switch self {
        case .compose, .search, .createNode, .notifications, .auth: true
        case .sidebar, .post, .browseNodes: false
        }
    }
}
enum AuthMode { case login, signup }

// MARK: - App State

@Observable
final class AppState {
    // Flow
    var authed = false
    var isGuest = false
    var authMode: AuthMode = .login
    var onboardingDone = false

    // Onboarding
    var interests: Set<String> = []

    // Main
    var tab: Tab = .home
    /// The app-level overlay. Task overlays (`Overlay.presentsFromTopHost`)
    /// present from whichever screen is on top when they are opened — see
    /// `overlayHost` — so opening the composer from a pushed page shows it over
    /// that page rather than under it.
    var overlay: Overlay? {
        didSet {
            guard let overlay, overlay.presentsFromTopHost, overlay != oldValue else { return }
            overlayHost = BrowserState.shared.topOverlayHost
        }
    }
    /// Which presentation host owns the current task overlay; nil is the root
    /// (`MainView`). Decided once, when the overlay opens, so a sheet or cover
    /// that registers above it later doesn't move it.
    private(set) var overlayHost: ObjectIdentifier?
    /// Blank placeholder until a real post is opened — never sample content.
    var selectedPost = Post(
        id: 0, node: "", avatarLetter: "N", variant: 0, time: "",
        title: "", excerpt: "", baseVotes: 0, comments: 0, hasImage: false
    )
    /// Local readers drawn inside content pages own horizontal drags while they
    /// are on screen, so the outer drawer's right-swipe must stay quiet.
    private var sidebarSwipeSuppressors: Set<UUID> = []
    var sidebarSwipeSuppressed: Bool { !sidebarSwipeSuppressors.isEmpty }

    func setSidebarSwipeSuppressed(_ suppressed: Bool, for token: UUID) {
        if suppressed {
            sidebarSwipeSuppressors.insert(token)
        } else {
            sidebarSwipeSuppressors.remove(token)
        }
    }

    /// Opens `post` in the reader, at reply `postNumber` when given. Every
    /// list that can open a post goes through here.
    func openReader(_ post: Post, postNumber: Int? = nil) {
        // A result tapped while the search field still has focus must not
        // leave the keyboard up under the reader.
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        markTopicOpened(id: post.id)
        selectedPost = post
        pendingReplyPostNumber = postNumber
        // The reader is an ordinary pushed page on the page stack, with the
        // system navigation bar — the same as nodes and profiles.
        openPostPage(post)
    }

    var likedPosts: Set<Int> = []
    var navCollapsed = false
    /// Node the composer should open with already selected, set by whoever
    /// opens it (the node page). Cleared by the composer once read, so a later
    /// compose started elsewhere doesn't inherit it.
    /// The guest prompt (`LoginPromptSheet`) waiting to be shown.
    var loginPrompt: LoginPromptContext?
    /// The app page for this slug starts the game as soon as it can, as 开始
    /// would (the sidebar's 最近玩过 rows).
    var autoStartAppSlug: String?
    /// The room an invite link asked the auto-started game to join.
    var autoStartGameRoom: String?
    /// A password-reset link opened the app: the set-new-password page.
    var resetPasswordToken: ResetPasswordToken?
    var composePreselectedNode: SidebarNodeSummary?
    /// The composer opens on its 交易 form (交易广场's 发布交易). Cleared by the
    /// composer once read.
    var composeStartsTrade = false
    /// The 草稿箱 draft the composer is continuing (`new_topic:…`).
    var composeDraftKey: String?
    /// A continued draft's tags, read by the composer once.
    var composePrefillTags: [String]?
    /// A reply draft from 草稿箱: the reader puts it back in its reply panel.
    var pendingReplyDraft: (text: String, replyTo: Int?, replyToUser: String?)?
    /// Title the composer opens pre-filled with, set when reposting a topic.
    /// Cleared by the composer once read.
    var composePrefillTitle: String?
    /// Body the composer opens with. Set when quoting a chat transcript, which
    /// the server renders as markdown — so it must go in verbatim, and the
    /// composer opens in source mode for it.
    var composePrefillBody: String?
    /// A topic being edited in the composer. The same screen as posting, so
    /// changing a node, a title and a body is one flow rather than three
    /// half-forms.
    var composeEditTarget: TopicEdit?

    struct TopicEdit: Identifiable, Equatable {
        let topicID: Int
        /// The first post, which is what carries the body.
        let postID: Int
        let title: String
        let raw: String
        let categoryID: Int?
        /// The post as it renders now, shown read-only above the editor: while
        /// editing source there is nothing else to compare against.
        let rendered: PostContent?
        /// The first post is hidden for breaking the rules and this edit
        /// sends it back to the AI (`rejudge`).
        var rejudge = false

        var id: Int { topicID }
    }

    /// The topic a repost quotes. Held as its own thing rather than a URL typed
    /// into the body: the composer shows it as the card it will become, and the
    /// link is prepended to the raw at submit time.
    var composeRepostTopic: RepostTopic?

    struct RepostTopic: Identifiable, Equatable {
        let id: Int
        let title: String
        let url: URL
        var node: String?
        var author: String?
        var excerpt: String?
        var imageURL: URL?
    }
    /// Text the search overlay opens with, e.g. "#slug " to scope to one node.
    /// Cleared by the search view once read.
    var searchInitialQuery = ""
    /// Bumped to ask whichever tab is on screen to scroll back to the top.
    ///
    /// A counter rather than a flag: two taps in a row are two requests, and a
    /// flag would need resetting by the receiver — which is a second write to
    /// coordinate. Screens watch it with `onChange` and don't have to reply.
    ///
    /// It exists because the control that asks lives in the tab bar's toolbar
    /// row, outside every screen's `ScrollViewReader`.
    var scrollToTopRequests = 0
    /// The search tab's query. Lives here because the field is the system one
    /// in the tab bar (`.searchable` on the TabView, in MainView), while the
    /// results render in SearchView — two views that never meet otherwise.
    var searchQuery = ""
    /// The search tab's scope row (全部/节点/帖子/…), rendered by the system
    /// at the top while search is presented.
    var searchScope: SearchScope = .all


    // MARK: Derived

    func isPinned(_ post: Post) -> Bool { post.pinned }

    func isLiked(_ post: Post) -> Bool { likedPosts.contains(post.id) }

    /// A row's standing vote. Local overrides win, so a tap answers at once and
    /// survives the list being remapped from a later fetch.
    func voteDirection(for post: Post) -> VoteDirection {
        voteOverrides[post.id] ?? post.voteDirection
    }

    /// The score with this session's own change folded in: the server's number
    /// plus the difference between where the vote is now and where it started.
    func voteScore(for post: Post) -> Int? {
        guard let base = post.voteScore else { return nil }
        guard let override = voteOverrides[post.id] else { return base }
        return base + scoreWeight(override) - scoreWeight(post.voteDirection)
    }

    /// The total number of actual votes with this session's own change folded in.
    /// Up and down both count as one vote; `.none` counts as zero.
    func voteCount(for post: Post) -> Int? {
        guard let base = post.voteCount else { return nil }
        guard let override = voteOverrides[post.id] else { return base }
        return base + votePresence(override) - votePresence(post.voteDirection)
    }

    private func scoreWeight(_ direction: VoteDirection) -> Int {
        switch direction {
        case .up: return 1
        case .down: return -1
        case .none: return 0
        }
    }

    private func votePresence(_ direction: VoteDirection) -> Int {
        direction == .none ? 0 : 1
    }

    /// Votes cast in this session, keyed by topic id. Kept here rather than in
    /// the feed store because the same row is drawn by the home feed, the node
    /// page and search, and all three should agree the moment one is tapped.
    var voteOverrides: [Int: VoteDirection] = [:]

    func castVote(_ direction: VoteDirection, on post: Post, reaction: String? = nil) {
        guard let postID = post.opPostID, canCastVote(direction, on: post) else { return }
        voteOverrides[post.id] = direction
        Task {
            do {
                try await DiscourseClient().castVote(
                    postID: postID,
                    direction: direction,
                    reaction: reaction
                )
            } catch {
                voteOverrides[post.id] = nil
                ToastCenter.shared.showError(error)
            }
        }
    }

    private func canCastVote(_ direction: VoteDirection, on post: Post) -> Bool {
        guard post.canVoteUp else { return false }
        return direction != .down || post.canVoteDown
    }

    func voteCount(_ post: Post) -> Int {
        post.baseVotes + (isLiked(post) ? 1 : 0)
    }

    func toggleLike(_ post: Post) {
        if likedPosts.contains(post.id) { likedPosts.remove(post.id) }
        else { likedPosts.insert(post.id) }
    }

    func toggleInterest(_ name: String) {
        if interests.contains(name) { interests.remove(name) }
        else { interests.insert(name) }
    }

    // MARK: Link routing

    /// Profile requested by a `/u/<name>` link. The post detail and feed watch
    /// this so a tapped mention lands on the native profile.
    ///
    /// A full-screen cover, presented by `ContentView`. That means it rises
    /// from the bottom, which reads as a modal for something that is really a
    /// page — but it is also what makes it work from *any* depth, including
    /// from the post reader, which draws in `MainView` below the covers. See
    /// the note on `Overlay`.
    var routedProfile: UserProfileTarget?

    /// An `@user` / `#node` / `#tag` badge tapped inside a post body.
    ///
    /// Deliberately separate from `routedProfile` and `routedNodeSlug`: a
    /// reference opens as a half sheet over what you were reading, while those
    /// two still take the whole screen when they come from the sidebar, an
    /// author row, or a notification.
    var routedReference: PostReference?

    /// A reply's post number to scroll to once the topic's replies load, set
    /// when a notification (or a deep link with a post anchor) opens a topic.
    /// The post detail consumes it; unset means "open at the top."
    var pendingReplyPostNumber: Int?
    /// Set by a list row's comment button: the reader opens its reply panel.
    var pendingReplyFocus = false

    /// Opens a nodeloc topic natively. Only the id is known from the URL, so
    /// the post detail fills in the rest when it loads the topic. `postNumber`,
    /// when present, scrolls to that reply once it's loaded.
    /// Topics opened this session, so their unread dot clears immediately
    /// without waiting for the list to reload from the server.
    var locallyReadTopicIDs: Set<Int> = []

    func markTopicOpened(id: Int) {
        locallyReadTopicIDs.insert(id)
    }

    /// Opens an app's page from a slug alone — the form `/apps/{slug}` carries,
    /// which is the universal link guideline 4.7.4 requires for each mini app.
    /// The directory opens first so there is something on screen while the
    /// payload loads.
    ///
    /// Pushed on the routed page stack, so it opens over whatever is showing —
    /// a pushed topic included. The page loads the app itself.
    func openApp(slug: String) {
        pushPage(.app(slug: slug, preloaded: nil))
    }

    /// `/games/<slug>?room=`: hands the room to the game when it is already
    /// open, else opens its page and starts it (gates included).
    func openGame(slug: String, room: String?) {
        if GameSession.deliverInvite(slug: slug, room: room) { return }
        autoStartAppSlug = slug
        autoStartGameRoom = room
        pushPage(.app(slug: slug, preloaded: nil))
    }

    /// An app the caller already has (a directory tile, a search result).
    func openApp(_ item: DirectoryApp) {
        pushPage(.app(slug: item.slug, preloaded: item))
    }

    /// The apps directory, as a page on the routed stack.
    func openAppsDirectory() {
        pushPage(.appsDirectory)
    }

    func openTopic(id: Int, postNumber: Int? = nil) {
        openTopicPage(id: id, postNumber: postNumber)
    }

    /// Opens the composer prefilled to quote a topic — the 转发 every surface
    /// offers. `url` is passed in because the canonical `/t/{slug}/{id}` is only
    /// known where the topic has been loaded; elsewhere the id-only form works.
    func startRepost(of post: Post, url: URL, author: String? = nil) {
        composePrefillTitle = post.title
        composeRepostTopic = RepostTopic(
            id: post.id,
            title: post.title,
            url: url,
            node: post.node,
            author: author ?? post.authorUsername,
            excerpt: post.excerpt.isEmpty ? nil : post.excerpt,
            imageURL: post.imageURL
        )
        withAnimation(.overlayPush) { overlay = .compose }
    }

    func openProfile(username: String) {
        // Through the other overload, so the presentation decision is made in
        // one place. Setting `routedProfile` here directly is what left this
        // route opening over the pinned sidebar while the rest opened beside it.
        openProfile(UserProfileTarget(username: username))
    }

    /// When the caller already has a name and avatar, so the page draws its
    /// header before the request lands.
    func openProfile(_ target: UserProfileTarget) {
        // Pinned-sidebar column presentation is unchanged (iPad). Everywhere
        // else a routed page goes onto the one page stack — see `pageStack`.
        if prefersColumnPresentation && pageStack.isEmpty {
            routedPageInColumn = true
            routedProfile = target
            return
        }
        pushPage(.profile(target))
    }

    // MARK: Page stack

    /// The routed pages — profiles, nodes and posts opened from anywhere —
    /// as one navigation stack in one full-screen cover (`RoutedPageStack`).
    ///
    /// They used to be separate covers plus the post overlay in `MainView`,
    /// which can't stack: a post opened from a profile had to *close* the
    /// profile first, and closing that cover over the search tab handed first
    /// responder back to the tab bar's search field — the keyboard came up
    /// under the reader with no way to dismiss it. Here each page pushes on top
    /// of the last and ‹ goes back exactly one step.
    var pageStack: [RoutedPage] = [] {
        didSet { pageStackChangedAt = Date() }
    }

    /// When the stack last changed. `RoutedPageStack` reads it to tell a push
    /// still on its way from a stack that has been sitting with nothing
    /// showing; not observed, nothing draws from it.
    @ObservationIgnored private(set) var pageStackChangedAt = Date.distantPast

    /// Where the page stack is drawn: `MainView`'s content column beside the
    /// pinned sidebar (iPad landscape), or a `ContentView` cover everywhere
    /// else. In the column a post opens in the right-hand pane and the sidebar
    /// stays put; as a cover it would hide the sidebar.
    ///
    /// Decided once, when the first page goes up, for the same reason as
    /// `routedPageInColumn`: moving a live stack between presenters would
    /// rebuild every page on it.
    var pageStackInColumn = false

    /// Back to the feed beside the pinned sidebar: whatever the column is
    /// showing in front of it goes. Only the column's own pages, never a cover.
    func closeColumnPages() {
        if pageStackInColumn { pageStack.removeAll() }
        guard routedPageInColumn else { return }
        routedNodeSlug = nil
        routedProfile = nil
        routedCustomFeed = nil
    }

    func pushPage(_ kind: RoutedPage.Kind) {
        // Whatever had focus underneath (the search field) must not get it
        // back when this cover goes away.
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        // A second tap while the first push is still on its way would stack
        // the same post twice.
        if case .post(let incoming) = kind, case .post(let top)? = pageStack.last?.kind, top.id == incoming.id {
            return
        }
        guard pageStack.isEmpty else {
            pageStack.append(RoutedPage(kind: kind))
            return
        }
        // Nothing up yet: put up the stack's clear base without animation —
        // the cover is transparent, so nothing visibly changes — and push the
        // page onto it on the next turn, so it arrives with the system push
        // rather than the cover sliding up from the bottom.
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) {
            pageStackInColumn = prefersColumnPresentation
            pageStack = [RoutedPage(kind: .base)]
        }
        DispatchQueue.main.async { [self] in
            guard pageStack.count == 1, case .base = pageStack[0].kind else { return }
            pageStack.append(RoutedPage(kind: kind))
        }
    }

    /// A tag a node page should pick once it shows: set by a tag under a
    /// post's title, taken by the node page with that slug.
    struct NodeTagRequest: Equatable {
        let slug: String
        let tag: String
    }
    var pendingNodeTag: NodeTagRequest?

    /// The node's page, from the n/slug in a post's bar: back to it when it
    /// is the page directly underneath, a fresh page otherwise. With a tag,
    /// the page opens filtered by it.
    func openNodeFromReader(slug: String, tag: String? = nil) {
        pendingNodeTag = tag.map { NodeTagRequest(slug: slug, tag: $0) }
        if pageStack.count >= 2, case .node(let node) = pageStack[pageStack.count - 2].kind, node.slug == slug {
            popPage()
        } else if pageStack.count == 2, case .base = pageStack[0].kind, routedNode?.slug == slug {
            // The reader sits over a node page shown as its own cover.
            popPage()
        } else {
            openNode(slug: slug)
        }
    }

    func popPage() {
        guard !pageStack.isEmpty else { return }
        pageStack.removeLast()
    }

    /// Whether the page on top is this topic's reader.
    func isReadingTopic(_ id: Int) -> Bool {
        if case .post(let top)? = pageStack.last?.kind { return top.id == id }
        return false
    }

    /// Runs `route`, which pushes a page, so that the page takes the place of
    /// the ones already up, as one change to the stack.
    ///
    /// For a link from outside the app (Telegram, a push banner). Emptying
    /// the stack and starting it again is two changes: the reader watched the
    /// post they had open pop back to the list and the new one push in, and
    /// a push that lands while that pop is still playing is one the
    /// navigation stack can lose, which leaves the clear cover up with
    /// nothing on it.
    func replacingPages(_ route: () -> Void) {
        guard pageStack.count > 1, case .base = pageStack[0].kind else {
            route()
            return
        }
        pageStack.removeSubrange(1...)
        route()
        // Nothing went up after all: a bare base is a clear cover over the
        // whole app.
        if pageStack.count == 1 { pageStack.removeAll() }
    }

    /// A topic opened from inside a routed page: pushed onto the stack when
    /// one is up, the usual reader overlay otherwise.
    func openTopicPage(id: Int, postNumber: Int? = nil, nodeSlug: String? = nil) {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        markTopicOpened(id: id)
        pendingReplyPostNumber = postNumber
        pushPage(.post(Post(
            id: id, node: nodeSlug.map { "n/\($0)" } ?? "", avatarLetter: "N", variant: id % 2, time: "",
            title: "", excerpt: "", baseVotes: 0, comments: 0, hasImage: false
        )))
    }

    /// A post the caller already has (a list row), pushed onto the stack.
    func openPostPage(_ post: Post) {
        markTopicOpened(id: post.id)
        pushPage(.post(post))
    }

    /// Node requested by a `/n/<slug>` or `/c/<slug>/<id>` link. The slug is
    /// all the URL carries; `NodeCatalog` resolves it to a full summary.
    var routedNodeSlug: String?

    /// The summary `routedNodeSlug` resolved to.
    ///
    /// Held here rather than in `ContentView` because two places present it: a
    /// root cover on the phone, and — with the sidebar pinned — the content
    /// column inside `MainView`, so the drawer stays beside the page it opened.
    var routedNode: SidebarNodeSummary?

    func openNode(slug: String) {
        routedPageInColumn = prefersColumnPresentation && pageStack.isEmpty
        routedNodeSlug = slug
    }

    /// Mirrors the `\.sidebarIsPinned` environment value for code *above*
    /// `MainView`, which sets it and therefore cannot be read from there.
    var sidebarIsPinned = false

    /// Where the current routed page (node, profile, custom feed) is drawn:
    /// `MainView`'s content column, or a `ContentView` cover.
    ///
    /// Decided once, when the page is opened, rather than derived while it is
    /// open. A live condition would move the page between the two presenters
    /// the moment anything opened on top of it — rebuilding it, and losing its
    /// scroll position on the way back.
    var routedPageInColumn = false

    /// Beside the pinned sidebar rather than over it — but only with nothing
    /// presented, since the column draws under every cover and sheet.
    private var prefersColumnPresentation: Bool {
        sidebarIsPinned && !UIApplication.isPresentingContext
    }

    /// A custom feed drawn in `MainView`'s content column beside the pinned
    /// sidebar. Everywhere else `openCustomFeed` pushes it on the page stack.
    var routedCustomFeed: CustomFeedTarget?

    /// - Parameter inColumn: Overrides where the page is drawn, for a caller
    ///   that knows better than `prefersColumnPresentation` can. Creating a feed
    ///   routes to it from the *completion of the form sheet*, while that sheet
    ///   is still on screen — so the automatic answer is "a cover", and the new
    ///   feed opened full screen over the sidebar a moment after the sheet that
    ///   made it had gone.
    func openCustomFeed(
        username: String,
        slug: String,
        name: String? = nil,
        inColumn: Bool? = nil
    ) {
        let target = CustomFeedTarget(username: username, slug: slug, name: name)
        // Beside the pinned sidebar when nothing is presented; everywhere else
        // onto the page stack, so it opens over a pushed page as well and the
        // pages it opens push on top of it.
        if inColumn ?? prefersColumnPresentation, pageStack.isEmpty {
            routedPageInColumn = true
            routedCustomFeed = target
            return
        }
        pushPage(.customFeed(target))
    }

    /// A group whose PM inbox a notification asked to open. The inbox watches
    /// this to switch to the 私信 pane and select that group's filter.
    var inboxRequestedGroup: String?

    /// Person whose chat a profile asked to open. The chat tab watches this,
    /// resolves the direct-message channel and pushes the conversation.
    var chatRequestedUsername: String?

    /// 聊天 from a profile. The profile is presented above the tabs, so its own
    /// screen still has to dismiss itself.
    func openDirectMessage(username: String) {
        overlay = nil
        tab = .chat
        chatRequestedUsername = username
    }

    /// Node whose group chat the node page asked to open. The chat tab
    /// watches this the way it watches `chatRequestedUsername`.
    var chatRequestedNodeSlug: String?

    /// 聊天 from a node page. Like a profile, the node page is presented above
    /// the tabs, so it still has to get itself out of the way.
    func openNodeChat(slug: String) {
        overlay = nil
        tab = .chat
        chatRequestedNodeSlug = slug
    }

    /// A group's PM inbox, pushed on the routed page stack so it opens from
    /// anywhere — switching the tab underneath a cover showed nothing.
    func openGroupInbox(group: String) {
        pushPage(.groupInbox(group: group))
    }

    // Auth copy
    var authTitle: String { authMode == .login ? "Welcome back." : "Create your account." }
    var authSubtitle: String {
        authMode == .login ? "Log in to keep up with your Nodes." : "Join NODELOC — it takes a minute."
    }
    var authCta: String { authMode == .login ? "Log in" : "Create account" }
}

// MARK: - Sample Data

enum SampleData {
    static let posts: [Post] = [
        Post(id: 1, node: "n/indiehackers", avatarLetter: "I", variant: 0, time: "2h",
             title: "Shipped my first paid feature after 40 rejections",
             excerpt: "Small win, but it finally clicked — here is what changed in how I talked to users.",
             baseVotes: 214, comments: 38, hasImage: false, pinned: true),
        Post(id: 2, node: "n/houseplants", avatarLetter: "H", variant: 1, time: "4h",
             title: "My monstera finally split a leaf after 2 years",
             excerpt: "Patience is apparently a fertilizer.",
             baseVotes: 89, comments: 12, hasImage: true),
        Post(id: 3, node: "n/retrogaming", avatarLetter: "R", variant: 0, time: "6h",
             title: "Found a sealed copy of the original cart at a garage sale",
             excerpt: "Paid $4. Still shaking.",
             baseVotes: 512, comments: 74, hasImage: true),
        Post(id: 4, node: "n/climbing", avatarLetter: "C", variant: 1, time: "9h",
             title: "Sent my first 5.11 today",
             excerpt: "Six months of Tuesday nights at the gym finally paid off.",
             baseVotes: 156, comments: 21, hasImage: false),
    ]

    static let comments: [PostComment] = [
        PostComment(id: 1, author: "juno_v", time: "1h",
                    text: "This is such a good reminder to actually talk to users instead of guessing.", votes: 24),
        PostComment(id: 2, author: "petra.k", time: "45m",
                    text: "Congrats! What was the one change that mattered most?", votes: 11),
        PostComment(id: 3, author: "devrel_marcus", time: "30m",
                    text: "Saving this thread for later, going through the same thing right now.", votes: 6),
        PostComment(id: 4, author: "lil_amber", time: "12m",
                    text: "Rejections are just data. Love seeing this pay off.", votes: 3),
    ]

    static let chats: [Chat] = [
        Chat(id: 1, name: "petra.k", letter: "P", variant: 0, lastMsg: "sent you the plant care doc", time: "2m", unread: true),
        Chat(id: 2, name: "n/climbing mods", letter: "C", variant: 1, lastMsg: "Your post was approved ✓", time: "1h", unread: true),
        Chat(id: 3, name: "juno_v", letter: "J", variant: 0, lastMsg: "haha yes exactly that", time: "3h", unread: false),
        Chat(id: 4, name: "devrel_marcus", letter: "D", variant: 1, lastMsg: "let’s hop on a call next week", time: "1d", unread: false),
        Chat(id: 5, name: "retro_sam", letter: "S", variant: 0, lastMsg: "deal, meet at the flea market?", time: "2d", unread: false),
    ]

    static let notifications: [AppNotification] = [
        AppNotification(id: 1, kind: .like, name: "juno_v", text: "liked your post in n/indiehackers", time: "10m", unread: true),
        AppNotification(id: 2, kind: .comment, name: "petra.k", text: "commented on your post", time: "32m", unread: true),
        AppNotification(id: 3, kind: .success, name: "n/climbing", text: "approved your membership request", time: "2h", unread: false),
        AppNotification(id: 4, kind: .like, name: "lil_amber", text: "liked your comment", time: "5h", unread: false),
        AppNotification(id: 5, kind: .star, name: "NODELOC", text: "Your weekly recap is ready", time: "1d", unread: false),
    ]

    static let communities: [Community] = [
        Community(id: 1, name: "n/design", letter: "D", variant: 0, members: "84k", desc: "Craft & critique"),
        Community(id: 2, name: "n/indiehackers", letter: "I", variant: 1, members: "61k", desc: "Build in public"),
        Community(id: 3, name: "n/houseplants", letter: "H", variant: 0, members: "47k", desc: "Leaf gang"),
        Community(id: 4, name: "n/retrogaming", letter: "R", variant: 1, members: "92k", desc: "Cartridges & consoles"),
        Community(id: 5, name: "n/climbing", letter: "C", variant: 0, members: "33k", desc: "Send it"),
    ]

    static let interestNames = ["Design", "Tech", "Gaming", "Fitness", "Plants", "Music", "Cooking", "Travel", "Books", "Startups"]
    static let activity: [Double] = [30, 55, 40, 80, 60, 25, 45]
    static let weekdays = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
    static let tags = ["#buildinpublic", "#firstascent", "#retro", "#plantcare", "#launchweek", "#gearcheck"]

    // Current user
    static let userName = "rowan.codes"
    static let userInitial = "R"
    static let userJoined = "Joined Mar 2024"
    static let userKarma = "2,481"
    static let userPosts = "64"
    static let userComments = "312"
}


/// One page on the routed page stack.
struct RoutedPage: Identifiable, Hashable {
    enum Kind {
        /// The stack's transparent bottom: what the first real page is pushed
        /// onto, so it arrives with the system push. Never shown by itself.
        case base
        case profile(UserProfileTarget)
        case node(SidebarNodeSummary)
        case post(Post)
        /// `/f/<username>/<slug>`, or a feed from the drawer or a profile.
        case customFeed(CustomFeedTarget)
        /// The apps directory grid.
        case appsDirectory
        /// One app's page. `preloaded` when the opener already has it (a
        /// directory tile); otherwise the page fetches it by slug.
        case app(slug: String, preloaded: DirectoryApp?)
        /// A group's PM inbox (`/u/<name>/messages/group/<group>`).
        case groupInbox(group: String)
        /// A home-feed list on its own page — the drawer's 热门.
        case feed(HomeFeed)
        /// 声望与成就 — the reader's own tier, tasks and achievements.
        case reputation
        /// 升级进度 — tier card, tasks and what each tier can do.
        case upgrade
        /// 交易广场 (`/market`), narrowed the way its link was.
        case market(MarketFilter)
        /// 财富排行榜 (`/rank`).
        case leaderboard
        /// 能量明细, the reader's own ledger (`/points`).
        case energy
        /// 邀请好友 (`/invites`).
        case invite
        /// A review queue, opened from a moderation notification: the site's
        /// (`node` nil) or a node's, on `item` when given.
        case reviewQueue(node: String?, item: Int?)
        /// 账号状态, from a penalty or appeal notification (`/appeal`).
        case accountStatus
        /// 管理台, the site's (`node` nil) or one managed node's.
        case moderationDashboard(node: String?)
        /// 草稿箱.
        case drafts
        /// 所有标签.
        case tags
        /// One tag's page, by name.
        case tag(String)
        /// 我的收藏, 我的节点, 我的交易, 新人指引.
        case saved
        case myNodes
        case trades
        /// One order of 我的交易 (`/trades?order=N`).
        case tradeOrder(id: Int)
        case onboardingGuide
        /// A node's management hub.
        case nodeAdmin(slug: String, name: String)
        /// 浏览记录.
        case history
        /// 设置, a preference page of it, and its account pages.
        case settings
        case settingsPreference(PreferenceGroup)
        case settingsAccount(SettingsAccountPage)
    }

    let id = UUID()
    let kind: Kind

    static func == (lhs: RoutedPage, rhs: RoutedPage) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}


/// Why a post is hidden, as far as this reader may know
/// (docs/specs/mobile-api.md「主题」, risk-control.md「AI 判定」).
struct PostHiddenState: Equatable, Sendable {
    /// `rule`, `spam`, `held`, `staff`, …; nil when the reader isn't told.
    var reason: String?
    /// The AI's or the staff member's sentence.
    var note: String?
    /// The author's edit re-judges it automatically.
    var rejudge = false

    var isHeld: Bool { reason == "held" }
    var isRule: Bool { reason == "rule" }
}

/// A post's translation note (mobile-api.md 帖子翻译).
struct PostTranslation: Equatable {
    /// The original's language in its own name (「简体中文」).
    let sourceName: String?
    /// The languages it can be read in besides the original, the reader's own
    /// first.
    let languages: [ServerLanguage]
    /// How many versions are at hand, the original included.
    let readyCount: Int
    /// The translation on screen; nil while it is the original.
    let shownLocale: String?
    let isTranslating: Bool
}
