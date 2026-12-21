//
//  RepostOriginCard.swift
//  nodeloc
//
//  A repost is a topic of its own whose first post holds only what the
//  reposter wrote; the topic it reposts arrives beside it as `repost`, in
//  topic lists and in the topic detail (mobile-api.md, 主题列表). This is that
//  original, drawn the way the web's 转发的帖子 card is: its node, author and
//  time, its title, its pictures or video — or its excerpt when it has
//  neither — and a foot with its votes and replies. Tapping the card opens
//  the original; the rest of the row still opens the repost.
//
//  An original the reader cannot see (a private node, deleted by its author,
//  removed by a moderator) is a dashed placeholder that says which, with no
//  title, author or node — the server sends none.
//

import SwiftUI

// MARK: - Model

/// The original topic a repost embeds, as the card draws it.
struct RepostOrigin: Hashable {
    enum Status: Hashable {
        /// Readable.
        case ok
        /// It has a reading threshold this reader does not meet: the title
        /// shows, the media and excerpt do not.
        case gated
        /// In a node the reader cannot see, or its first post is hidden.
        case privateNode
        /// Its author deleted it.
        case deleted
        /// A moderator removed it.
        case removed
    }

    let id: Int
    let state: Status
    var title = ""
    /// `n/slug`, the form `Post.node` has.
    var node = ""
    var author: String?
    /// Relative, like a row's own time.
    var time = ""
    var excerpt = ""
    var media: [PostMedia] = []
    var videoURL: URL?
    var videoPosterURL: URL?
    var videoDuration: Double?
    var videoAspect: CGFloat?
    var votes = 0
    var comments = 0
    /// Marked NSFW: its media and excerpt stay folded on the card.
    var isAdult = false

    /// Drawn as a card rather than as the dashed placeholder.
    var isAvailable: Bool { state == .ok || state == .gated }

    /// Whether the card shows the original's media at all.
    var showsMedia: Bool {
        state == .ok && !isAdult && (videoURL != nil || !media.isEmpty)
    }

    /// Whether the card shows the original's excerpt: only when there is no
    /// media to show in its place, as the web's card.
    var showsExcerpt: Bool {
        state == .ok && !isAdult && !showsMedia && !excerpt.isEmpty
    }

    init?(_ repost: NLRepost?) {
        guard let repost else { return nil }
        id = repost.id
        let unavailable = repost.unavailable ?? false
        switch repost.state {
        case "gated": state = unavailable ? .deleted : .gated
        case "private": state = .privateNode
        case "removed": state = .removed
        case "deleted": state = .deleted
        // A state this version doesn't know: a card if the server sent one,
        // the placeholder otherwise.
        default: state = unavailable ? .deleted : .ok
        }
        guard isAvailable else { return }
        title = (repost.title ?? "").breakingLongTokens()
        node = repost.nodeSlug.map { "n/\($0)" } ?? ""
        author = repost.author
        time = DiscourseFormat.relative(repost.createdAt)
        excerpt = DiscourseFormat.plainText(repost.excerpt)
        votes = repost.voteScore ?? 0
        comments = repost.replyCount ?? 0
        isAdult = repost.adult ?? false
        let card = CardMediaMapping(repost.cardMedia)
        media = card?.images ?? []
        if media.isEmpty, card?.videoURL == nil,
           let image = repost.imageUrl.flatMap({ NodeSummaryFactory.resolvedURL($0) }) {
            // An older server sends the first image alone.
            media = [PostMedia(url: image, width: nil, height: nil)]
        }
        videoURL = card?.videoURL
        videoPosterURL = card?.posterURL
        videoDuration = card?.duration
        videoAspect = card?.aspect
    }

    /// The original as a list row, which is what the reader opens and what
    /// the shared thumbnail draws.
    var post: Post {
        let withMedia = showsMedia
        return Post(
            id: id,
            node: node.isEmpty ? "n/nodeloc" : node,
            avatarLetter: String((author ?? "N").prefix(1)).uppercased(),
            variant: id % 2,
            time: time,
            title: title,
            excerpt: showsExcerpt ? excerpt : "",
            baseVotes: max(votes, 0),
            comments: comments,
            hasImage: withMedia && !media.isEmpty,
            imageURL: withMedia ? (media.first?.url ?? videoPosterURL) : nil,
            authorUsername: author,
            media: withMedia ? media : [],
            videoURL: withMedia ? videoURL : nil,
            videoPosterURL: withMedia ? videoPosterURL : nil,
            videoDuration: withMedia ? videoDuration : nil,
            videoAspect: withMedia ? videoAspect : nil
        )
    }
}

// MARK: - The card

/// The embedded original under a repost's title.
struct RepostOriginCard: View {
    enum Style {
        /// The original's media at full width: an image pager or the inline
        /// video (卡片 rows and the topic page).
        case large
        /// The title beside a 96×72 thumbnail (展开 rows).
        case thumbnail
    }

    @Environment(AppState.self) private var app
    let origin: RepostOrigin
    var style: Style = .large
    /// Told when the card opens the original, before the reader is shown.
    var onOpen: (() -> Void)? = nil
    @State private var mediaPage = 0

    private static let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)

    var body: some View {
        if origin.isAvailable {
            card
        } else {
            placeholder
        }
    }

    // MARK: Available

    private var card: some View {
        VStack(alignment: .leading, spacing: 8) {
            head

            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    EmojiInlineText(text: origin.title, pointSize: 15)
                        .font(Theme.heading(15, weight: .semibold))
                        .lineSpacing(3)
                        .foregroundStyle(Theme.text)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    note
                }
                if style == .thumbnail, origin.showsMedia {
                    FeedRowThumbnail(post: origin.post)
                }
            }

            if style == .large, origin.showsMedia {
                media
            }

            foot
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface, in: Self.shape)
        .overlay { Self.shape.strokeBorder(Theme.divider, lineWidth: 1) }
        .contentShape(Self.shape)
        .onTapGesture(perform: openOrigin)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(AppString("原帖：\(origin.title)"))
        .accessibilityAddTraits(.isButton)
    }

    /// n/slug · u/author · time, on one line.
    private var head: some View {
        HStack(spacing: 6) {
            if !origin.node.isEmpty {
                FeedNodeAvatar(nodeLabel: origin.node, size: 18)
                Text(origin.node)
                    .font(Theme.body(13, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)
            }
            if let author = origin.author, !author.isEmpty {
                Text("· u/\(author)")
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-2)
            }
            if !origin.time.isEmpty {
                Text("· \(origin.time)")
                    .lineLimit(1)
                    .fixedSize()
            }
            Spacer(minLength: 0)
        }
        .font(Theme.body(13))
        .foregroundStyle(Theme.textMuted)
    }

    /// Under the title: why there is nothing more to show (threshold, NSFW),
    /// or the excerpt when the original has no media.
    @ViewBuilder
    private var note: some View {
        if origin.state == .gated {
            hint(AppString("正文有阅读门槛"), systemImage: "lock.fill")
        } else if origin.isAdult {
            hint(AppString("NSFW 内容已折叠，到原帖查看"), systemImage: "eye.slash")
        } else if origin.showsExcerpt {
            EmojiInlineText(text: origin.excerpt, pointSize: 13)
                .font(Theme.body(13))
                .lineSpacing(3)
                .foregroundStyle(Theme.text.opacity(0.72))
                .lineLimit(3)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func hint(_ text: String, systemImage: String) -> some View {
        Label(text, systemImage: systemImage)
            .labelStyle(CompactLabelStyle())
            .font(Theme.body(12, weight: .semibold))
            .foregroundStyle(Theme.textMuted)
    }

    /// The original's video or pictures, drawn by the feed's own views. A tap
    /// on either opens the original, where the full player and viewer are.
    @ViewBuilder
    private var media: some View {
        if let videoURL = origin.videoURL {
            FeedVideoTile(
                url: videoURL,
                posterURL: origin.videoPosterURL ?? origin.media.first?.url,
                duration: origin.videoDuration,
                knownAspect: origin.videoAspect,
                onTap: openOrigin
            )
        } else if !origin.media.isEmpty {
            FeedMediaCarousel(items: origin.media, selection: $mediaPage, onTap: openOrigin)
        }
    }

    /// "N 赞同 · N 条评论" and 查看原帖 at the trailing edge.
    private var foot: some View {
        HStack(spacing: 8) {
            Text(AppString("\(CompactTopicRow.count(origin.votes)) 赞同 · \(CompactTopicRow.count(origin.comments)) 条评论"))
                .font(Theme.body(12))
                .foregroundStyle(Theme.textMuted)
                .monospacedDigit()
                .lineLimit(1)
            Spacer(minLength: 0)
            Text(AppString("查看原帖"))
                .font(Theme.body(12, weight: .bold))
                .foregroundStyle(Theme.accent)
                .fixedSize()
        }
    }

    private func openOrigin() {
        onOpen?()
        app.openReader(origin.post)
    }

    // MARK: Unavailable

    /// The dashed box for an original this reader cannot see. It opens
    /// nothing of its own; a tap falls through to the row.
    private var placeholder: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: placeholderSymbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Theme.textFaint)
                .frame(width: 20, height: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(RepostWording.unavailableTitle(origin.state))
                    .font(Theme.body(13, weight: .semibold))
                    .foregroundStyle(Theme.textMuted)
                Text(RepostWording.unavailableDetail(origin.state))
                    .font(Theme.body(12))
                    .foregroundStyle(Theme.textFaint)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay {
            Self.shape.strokeBorder(Theme.divider, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
        }
        .accessibilityElement(children: .combine)
    }

    private var placeholderSymbol: String {
        switch origin.state {
        case .privateNode: return "lock.fill"
        case .removed: return "shield.fill"
        default: return "trash"
        }
    }
}

// MARK: - The 紧凑 line

/// One line under a 紧凑 row's title: where the topic was reposted from, or
/// why the original cannot be shown.
struct RepostFromLine: View {
    let origin: RepostOrigin

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "arrow.2.squarepath")
                .font(.system(size: 10, weight: .bold))
                .accessibilityHidden(true)
            Text(RepostWording.fromLine(origin))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .font(Theme.body(12))
        .foregroundStyle(Theme.textMuted)
    }
}

// MARK: - Wording

/// The card's sentences, as the web writes them.
enum RepostWording {
    static func unavailableTitle(_ state: RepostOrigin.Status) -> String {
        switch state {
        case .privateNode: return AppString("原帖在一个私密节点里")
        case .removed: return AppString("原帖已被版主移除")
        default: return AppString("原帖已被作者删除")
        }
    }

    static func unavailableDetail(_ state: RepostOrigin.Status) -> String {
        switch state {
        case .privateNode: return AppString("加入那个节点之后才能看")
        default: return AppString("转发的人写的话和这里的评论都还在")
        }
    }

    /// "转发自 n/slug · u/author · N 赞同 · N 条评论".
    static func fromLine(_ origin: RepostOrigin) -> String {
        guard origin.isAvailable else { return unavailableTitle(origin.state) }
        let votes = CompactTopicRow.count(origin.votes)
        let comments = CompactTopicRow.count(origin.comments)
        let author = origin.author ?? ""
        if author.isEmpty {
            return AppString("转发自 \(origin.node) · \(votes) 赞同 · \(comments) 条评论")
        }
        return AppString("转发自 \(origin.node) · u/\(author) · \(votes) 赞同 · \(comments) 条评论")
    }
}
