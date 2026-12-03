//
//  EmojiInlineText.swift
//  nodeloc
//
//  List titles and excerpts with the site's custom emoji drawn inline.
//

import SwiftUI

/// A row's title or excerpt as `Text`, with site emoji as images.
///
/// List answers are plain text: the server flattens a custom emoji's `<img>`
/// to its `:code:` (t/120580's excerpt ends "崩了？:xhj27:各位…"), which used
/// to reach the screen literally. Codes the emoji catalog knows go through the
/// reader's own inline renderer, so they look as they do in the post; unknown
/// ones (a time like "13:00:00", a typo) stay as typed. Standard emoji already
/// arrive as characters.
struct EmojiInlineText: View {
    let text: String
    /// The font's size, which the emoji are drawn at.
    let pointSize: CGFloat

    private var catalog: EmojiCatalog { .shared }

    var body: some View {
        if text.contains(":") {
            PostInlineRenderer.text(
                for: Self.inlines(text, catalog: catalog),
                metrics: PostTextMetrics(bodySize: pointSize),
                emoji: EmojiImageStore.shared
            )
            // Disk-cached after the first launch, so this is normally a no-op.
            .task { await EmojiCatalog.shared.loadIfNeeded() }
        } else {
            Text(text)
        }
    }

    private static func inlines(_ text: String, catalog: EmojiCatalog) -> [PostInline] {
        var inlines: [PostInline] = []
        var rest = text[...]
        for match in text.matches(of: /:([a-z0-9_+\-]{1,40}):/) {
            guard let url = catalog.emoji(named: String(match.output.1))?.url else { continue }
            let before = rest[..<match.range.lowerBound]
            if !before.isEmpty { inlines.append(.text(String(before))) }
            inlines.append(.emoji(url: nodelocSiteURL(url)?.absoluteString ?? url, shortcode: String(match.output.0)))
            rest = text[match.range.upperBound...]
        }
        if !rest.isEmpty { inlines.append(.text(String(rest))) }
        return inlines
    }
}
