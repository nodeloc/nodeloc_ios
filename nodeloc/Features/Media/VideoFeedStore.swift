//
//  VideoFeedStore.swift
//  nodeloc
//
//  Supplies "one more video" for the full-screen player's upward swipe.
//

import Foundation
import UIKit

/// What plays next, for the player to page into.
///
/// Source is the backend's `/api/v1/topics/{id}/next-videos` (docs/specs/
/// mobile-api.md 「视频流」): topics whose opening post has an uploaded video,
/// picked for this viewer — mostly what they tend to watch, with places kept
/// for what they do not. Every refill tells the server what this walk has
/// shown so far, in order, and asks what follows the last of them. That keeps
/// a batch from repeating the one before, and it is how the server knows what
/// the viewer has just had three of. Once it has nothing new it answers from
/// what was already shown, and the walk ends there instead of going round.
///
/// It returns topic metadata only, so each pick costs a second request for the
/// topic itself. That is also what supplies the chrome — author, likes, reply
/// count, and the first post's id so a like can go to the server.
@MainActor
@Observable
final class VideoFeedStore {
    static let shared = VideoFeedStore()

    struct Item: Identifiable {
        let post: Post
        let video: PostVideo
        var id: Int { post.id }
    }

    private let client = DiscourseClient()
    /// Topic ids from the server not yet turned into items.
    private var queue: [Int] = []
    /// Every topic this walk has been given, in the order it plays them,
    /// starting with the one it opened on.
    private var shown: [Int] = []
    /// The topic the current walk started from. A pager opened on another one
    /// starts a new walk.
    private var anchor: Int?
    private var walking = false
    /// Each topic's poster, as the server listed it, for the pager to draw
    /// while the clip starts.
    private var posters: [Int: URL] = [:]
    /// Shared so two swipes in a row await one request rather than racing.
    private var fetchTask: Task<Bool, Never>?

    /// How many of a batch's covers are fetched as soon as it arrives.
    private static let postersAhead = 3

    private init() {}

    /// The next video to show after `start`, the clip the pager opened on.
    /// `excluded` is what's already in the pager.
    func next(after start: Int?, excluding excluded: Set<Int>) async -> Item? {
        if !walking || start != anchor {
            walking = true
            anchor = start
            queue = []
            shown = start.map { [$0] } ?? []
        }
        // Bounded: a batch can be nothing but topics whose video has gone, and
        // the server is not asked forever.
        for _ in 0..<3 {
            if let item = await takeNext(excluding: excluded) { return item }
            guard await refill() else { return nil }
        }
        return nil
    }

    private func takeNext(excluding excluded: Set<Int>) async -> Item? {
        while !queue.isEmpty {
            let topicID = queue.removeFirst()
            guard !excluded.contains(topicID) else { continue }
            if let item = await item(forTopicID: topicID) { return item }
            // No playable video in the first post after all (the upload could
            // have been removed since); try the next id.
        }
        return nil
    }

    /// False when the server had nothing new to give.
    private func refill() async -> Bool {
        if let fetchTask { return await fetchTask.value }
        let task = Task { await fetchNext() }
        fetchTask = task
        let got = await task.value
        fetchTask = nil
        return got
    }

    private func fetchNext() async -> Bool {
        guard let response = try? await client.videoSuggestions(afterTopicID: shown.last, seen: Array(shown.dropLast())) else { return false }
        var fresh: [Int] = []
        for id in (response.topics ?? []).map(\.id) where !shown.contains(id) && !fresh.contains(id) {
            fresh.append(id)
        }
        guard !fresh.isEmpty else { return false }
        for topic in response.topics ?? [] where fresh.contains(topic.id) {
            if let poster = topic.imageUrl.flatMap({ PostInlineRenderer.resolvedLink($0) }) {
                posters[topic.id] = poster
            }
        }
        // The next few covers, fetched now, so a swipe lands on a picture
        // rather than black while the stream starts.
        for id in fresh.prefix(Self.postersAhead) {
            if let poster = posters[id] { VideoPoster.prefetch(poster) }
        }
        shown.append(contentsOf: fresh)
        queue.append(contentsOf: fresh)
        return true
    }

    /// Turns a suggested topic into something the player can show: the video out
    /// of its first post's cooked HTML, plus the chrome around it.
    private func item(forTopicID topicID: Int) async -> Item? {
        guard let topic = try? await client.topic(id: topicID),
              let firstPost = topic.postStream.posts.first
        else { return nil }

        let content = await PostHTMLParser.parse(firstPost.cooked)
        guard var video = content.videos.first else { return nil }
        if video.posterSrc == nil, let poster = posters[topicID] {
            video.posterSrc = poster.absoluteString
        }
        // Warmed before the page exists: the poster, and the stream lookup
        // the page would otherwise make only once it is on screen.
        if let poster = video.posterSrc.flatMap({ PostInlineRenderer.resolvedLink($0) }) {
            VideoPoster.prefetch(poster)
        }
        let warm = video
        Task { _ = await AnyVideoResolver.shared.playableURL(for: warm) }

        var node: SidebarNodeSummary?
        if let categoryID = topic.categoryId {
            node = await NodeCatalog.shared.node(id: categoryID)
        }
        let post = Post(
            id: topic.id,
            node: node.map { "n/\($0.slug)" } ?? "n/nodeloc",
            avatarLetter: String((firstPost.username ?? "N").prefix(1)).uppercased(),
            variant: topic.id % 2,
            time: DiscourseFormat.relative(firstPost.createdAt),
            title: topic.title,
            excerpt: "",
            baseVotes: firstPost.likeCount,
            // discourse-vote, so a recommendation gets the same up/score/down
            // control as the topic it came from rather than a bare like.
            voteScore: firstPost.voteScore,
            voteDirection: firstPost.voteDirection ?? .none,
            canVoteDown: firstPost.canVoteDown ?? false,
            opPostID: firstPost.id,
            comments: max(0, (topic.postsCount ?? 1) - 1),
            hasImage: false,
            avatarURL: firstPost.avatarTemplate.flatMap { client.avatarURL(template: $0, size: 120) },
            authorUsername: firstPost.username,
            authorName: firstPost.name,
            videoURL: PostInlineRenderer.resolvedLink(video.src)
        )
        return Item(post: post, video: video)
    }
}

/// The cover drawn behind a full-screen clip until its first frame is ready,
/// as short-video apps do, so a swipe never lands on black.
enum VideoPoster {
    /// The decode size the pager draws covers at; prefetches decode to the
    /// same, so the page finds the picture in memory.
    static let maxPointSize: CGFloat = 1000

    @MainActor
    static func prefetch(_ url: URL) {
        let maxPixel = Int(maxPointSize * UITraitCollection.current.displayScale)
        guard RemoteImageMemoryCache.shared.image(for: url, atLeast: maxPixel) == nil else { return }
        Task {
            guard let image = await RemoteImageDiskCache.shared.image(for: url, maxPixel: maxPixel) else { return }
            RemoteImageMemoryCache.shared.insert(image, for: url, maxPixel: maxPixel)
        }
    }
}
