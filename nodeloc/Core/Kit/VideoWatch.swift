//
//  VideoWatch.swift
//  nodeloc
//
//  What the full-screen video feed tells the server about a viewing session.
//

import Foundation

/// Adds up how long a clip really ran.
///
/// Fed from the player's periodic time observer, which fires only while time
/// is moving. A tick counts the stretch since the one before it when the player
/// was running at both ends; the first tick after a pause or a stall arrives
/// long after the last and is left out, which is what `longestStretch` is for.
/// The clip loops, so the total can pass its length — the position alone would
/// say nothing of how long anyone stayed.
nonisolated struct VideoWatchMeter: Sendable {
    /// Seconds played so far.
    private(set) var played: TimeInterval = 0
    private var lastTick: TimeInterval?

    /// Longer than any gap between two ticks of uninterrupted playback.
    static let longestStretch: TimeInterval = 1

    mutating func tick(at now: TimeInterval, playing: Bool) {
        if playing, let lastTick, now > lastTick, now - lastTick < Self.longestStretch {
            played += now - lastTick
        }
        lastTick = playing ? now : nil
    }
}

nonisolated enum VideoSeen {
    /// The server reads no more of `seen` than this, and it reads the end.
    static let limit = 60

    /// The `seen` parameter of next-videos: topic ids this session has shown,
    /// oldest first, comma separated. Empty when there is nothing to send.
    static func query(_ seen: [Int]) -> [URLQueryItem] {
        guard !seen.isEmpty else { return [] }
        return [URLQueryItem(name: "seen", value: seen.suffix(limit).map(String.init).joined(separator: ","))]
    }
}
