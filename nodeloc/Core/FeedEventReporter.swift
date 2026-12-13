//
//  FeedEventReporter.swift
//  nodeloc
//
//  Tells the server what the reader saw and opened in topic lists.
//

import Foundation

/// The one place every topic list reports what the reader saw and opened
/// (`POST /api/v1/feed/events`; docs/specs/feed.md 「曝光与点击统计」), so the
/// home tabs, node and tag pages, custom feeds, search and 相关主题 count,
/// batch and send the same way.
///
/// `list` is the server's name for the kind of list (`hot`, `node`, `tag`,
/// `custom`, `search`, `related`, …). `scope` names one list on screen among
/// those sharing that name — two node pages, the home tab's 热门 and the
/// drawer's — so a row counts as seen once per load of *that* list. Each
/// store that holds a list takes its own from `newScope()` and calls
/// `reloaded` when it loads the list afresh; the scope never leaves the
/// device.
///
/// Seen rows wait a few seconds and go out together; an opening sends what
/// is waiting at once, and so does the app leaving the foreground
/// (`nodelocApp`). Signed-out readers are not recorded.
@MainActor
final class FeedEventReporter {
    static let shared = FeedEventReporter()

    private let client = DiscourseClient()
    private var log = FeedEventLog()
    private var pendingFlush: Task<Void, Never>?

    /// How long seen rows wait to be told together: a scroll passes dozens.
    private static let flushDelay: Duration = .seconds(5)

    private init() {}

    /// A scope for one list on screen, unlike any other's. Per store rather
    /// than per node or tag: the same node can be open on two pages at once,
    /// and each is its own visit.
    nonisolated static func newScope() -> String { UUID().uuidString }

    // MARK: - Rows

    /// The row came on screen. `rows` is the list as drawn (blocked authors
    /// and the like already taken out), which is where its position counts.
    func seen(_ post: Post, in rows: [Post], list: String, scope: String) {
        guard let position = rows.firstIndex(where: { $0.id == post.id }) else { return }
        seen(list: list, scope: scope, topicID: post.id, position: position)
    }

    /// The reader opened the row's topic.
    func opened(_ post: Post, in rows: [Post], list: String) {
        guard let position = rows.firstIndex(where: { $0.id == post.id }) else { return }
        opened(list: list, topicID: post.id, position: position)
    }

    // MARK: - Events

    func seen(list: String, scope: String, topicID: Int, position: Int) {
        guard DiscourseAuth.shared.isAuthenticated else { return }
        log.seen(list: list, scope: scope, topicID: topicID, position: position)
        guard pendingFlush == nil, !log.isEmpty else { return }
        pendingFlush = Task { [weak self] in
            try? await Task.sleep(for: Self.flushDelay)
            // Cancelled by a flush that has already sent what was waiting.
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    /// Every opening counts, and goes out at once: the reader is leaving the
    /// list, and what they saw on the way goes with it.
    func opened(list: String, topicID: Int, position: Int) {
        guard DiscourseAuth.shared.isAuthenticated else { return }
        log.opened(list: list, topicID: topicID, position: position)
        flush()
    }

    /// The list was loaded afresh (first load, pull to refresh, another
    /// ordering, another batch): its rows have not been seen yet.
    func reloaded(list: String, scope: String) {
        log.reloaded(list: list, scope: scope)
    }

    /// Sends what is waiting. The requests are not tied to any screen's
    /// life: the last batch goes out as the reader leaves.
    func flush() {
        pendingFlush?.cancel()
        pendingFlush = nil
        let batches = log.drain()
        guard !batches.isEmpty else { return }
        let client = client
        Task {
            for batch in batches {
                try? await client.reportFeedEvents(list: batch.list, events: batch.events)
            }
        }
    }
}
