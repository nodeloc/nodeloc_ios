//
//  AuthorNameLabel.swift
//  nodeloc
//
//  The name in a post's author line, the same as the web's post page (design
//  Post, 「昵称 + 用户名」, 2026-12-15): a nickname in bold followed by a muted,
//  regular-weight `u/username`; without a nickname only a bold `u/username`.
//  The server sends the nickname as `author_name`, empty when there is none or
//  when it is just the username again.
//
//  A long nickname truncates and the username never does: the username is who
//  someone is, while anyone can choose any nickname.
//

import SwiftUI

struct AuthorNameLabel: View {
    let username: String
    let nickname: String?
    var size: CGFloat = 13
    var color: Color = Theme.text

    var body: some View {
        // The nested view's stub for a deleted reply carries no author: no
        // bare "u/".
        if username.isEmpty {
            EmptyView()
        } else if let nickname = Self.shown(nickname, username: username) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(verbatim: nickname)
                    .font(Theme.body(size, weight: .semibold))
                    .foregroundStyle(color)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    // Gives way first when the line is full, before the
                    // username, the chips or the time.
                    .layoutPriority(-1)
                Text(verbatim: "u/\(username)")
                    .font(Theme.body(size - 1))
                    .foregroundStyle(Theme.textMuted)
                    .lineLimit(1)
                    .fixedSize()
            }
        } else {
            Text(verbatim: "u/\(username)")
                .font(Theme.body(size, weight: .semibold))
                .foregroundStyle(color)
                .lineLimit(1)
        }
    }

    /// The nickname worth showing: trimmed, and nil when empty or just the
    /// username in another case. The server already does this; a cached
    /// topic from an older build or a wrapped name should not show twice.
    static func shown(_ nickname: String?, username: String) -> String? {
        guard let trimmed = nickname?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.caseInsensitiveCompare(username) != .orderedSame
        else { return nil }
        return trimmed
    }
}
