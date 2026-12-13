//
//  FeedEvents.swift
//  nodeloc
//
//  What a topic list tells the server about what the reader saw and opened.
//

import Foundation

/// One thing a reader did with a topic in a list: saw it or opened it.
/// `position` is where the topic stood in the list, counted from zero.
nonisolated struct FeedEvent: Equatable, Sendable {
    enum Kind: String, Sendable {
        case impression, click
    }

    let topicID: Int
    let kind: Kind
    let position: Int

    /// The most the server takes in one request.
    static let maxPerRequest = 100

    var json: [String: Any] { ["topic_id": topicID, "kind": kind.rawValue, "position": position] }
}

/// What the reader saw and opened in topic lists, waiting to be told to the
/// server (docs/specs/feed.md 「曝光与点击统计」).
///
/// A row counts as seen once per load of its list, however often it scrolls
/// past; a reload is a new visit and counts again. Every opening counts.
/// Events are kept apart by list because the request names one list.
///
/// `list` is the server's name for a kind of list (`hot`, `node`, `tag`, …),
/// and many lists share one: two node pages are both `node`, and the same
/// topic can stand in each. `scope` tells such lists apart for the "seen
/// once" bookkeeping, and only for that — it is never sent.
nonisolated struct FeedEventLog: Sendable {
    private struct Sighting: Hashable {
        let list: String
        let scope: String
        let topicID: Int
    }

    private var shown: Set<Sighting> = []
    private var pending: [(list: String, event: FeedEvent)] = []

    var isEmpty: Bool { pending.isEmpty }

    mutating func seen(list: String, scope: String = "", topicID: Int, position: Int) {
        guard position >= 0,
              shown.insert(Sighting(list: list, scope: scope, topicID: topicID)).inserted
        else { return }
        pending.append((list, FeedEvent(topicID: topicID, kind: .impression, position: position)))
    }

    mutating func opened(list: String, topicID: Int, position: Int) {
        guard position >= 0 else { return }
        pending.append((list, FeedEvent(topicID: topicID, kind: .click, position: position)))
    }

    /// The list was loaded afresh: what is in it has not been seen yet.
    /// Other lists of the same name keep what they have shown.
    mutating func reloaded(list: String, scope: String = "") {
        shown = shown.filter { $0.list != list || $0.scope != scope }
    }

    /// Hands over everything waiting, in requests the server accepts: one list
    /// each, in the order the lists were first touched.
    mutating func drain() -> [(list: String, events: [FeedEvent])] {
        var order: [String] = []
        var byList: [String: [FeedEvent]] = [:]
        for (list, event) in pending {
            if byList[list] == nil { order.append(list) }
            byList[list, default: []].append(event)
        }
        pending = []
        var out: [(list: String, events: [FeedEvent])] = []
        for list in order {
            let events = byList[list] ?? []
            var start = 0
            while start < events.count {
                let end = min(start + FeedEvent.maxPerRequest, events.count)
                out.append((list, Array(events[start..<end])))
                start = end
            }
        }
        return out
    }
}
