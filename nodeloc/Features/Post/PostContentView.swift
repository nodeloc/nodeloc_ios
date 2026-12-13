//
//  PostContentView.swift
//  nodeloc
//
//  Renders a parsed `PostContent` tree as native SwiftUI.
//
//  One view per block type, stacked vertically. Inline runs become
//  `AttributedString` where possible, with one exception: SwiftUI's
//  AttributedString has no image-attachment equivalent to NSTextAttachment, so
//  inline emoji are spliced in by concatenating `Text` values. That is the only
//  way to keep emoji in the text flow without giving up line wrapping.
//

import AVKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Emoji

/// Loads and caches inline emoji images. Emoji repeat constantly within a
/// topic, so one shared store keyed by URL avoids refetching per post.
@MainActor
@Observable
final class EmojiImageStore {
    static let shared = EmojiImageStore()

    /// Emoji repeat heavily, so these stay cached across topics — but they were
    /// two dictionaries that only ever grew. NSCache bounds them and drops them
    /// under pressure; a re-decode is cheap at this size.
    private let images = NSCache<NSString, UIImage>()
    /// Bookkeeping only. Ignored by observation: `loadIfNeeded` runs from
    /// inside view bodies, and mutating tracked state there invalidates the
    /// very view being rendered.
    @ObservationIgnored private var loading: Set<String> = []
    /// Point sizes asked for while a url was loading, so its scaled copies can
    /// be drawn off the main thread before the view asks again.
    @ObservationIgnored private var requestedSides: [String: Set<Int>] = [:]
    @ObservationIgnored private var bumpScheduled = false
    /// Scaled copies keyed by url + point size. `Text(Image(...))` renders an
    /// image at its intrinsic size and ignores `.resizable()`, so the UIImage
    /// itself has to be redrawn at the text's size.
    private let scaled = NSCache<NSString, UIImage>()
    /// See `VideoPosterStore.generation`: NSCache mutations are invisible to
    /// `@Observable`, and a loaded emoji must replace its `:shortcode:`.
    ///
    /// Every emoji paragraph reads this, so each bump re-renders all of them.
    /// Bumps are batched (`scheduleBump`): a topic with forty emoji used to
    /// re-render every paragraph forty times as they trickled in.
    private var generation = 0

    private init() {
        images.countLimit = 256
        images.totalCostLimit = 8 * 1024 * 1024
        scaled.countLimit = 512
        scaled.totalCostLimit = 8 * 1024 * 1024
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.images.removeAllObjects()
                self.scaled.removeAllObjects()
            }
        }
    }

    func image(for urlString: String) -> UIImage? {
        _ = generation
        return images.object(forKey: urlString as NSString)
    }

    /// Emoji sized to sit on a line of `pointSize` text.
    func image(for urlString: String, pointSize: CGFloat) -> UIImage? {
        _ = generation
        // One em, which is what the site's own cooked-post CSS says
        // (`img.emoji { width: 1em; height: 1em }`). This used to be 1.15em, and
        // nodeloc's custom emoji are dense edge-to-edge art with none of the
        // padding Apple's have — at 1.15em they towered over the sentence.
        //
        // Round so a handful of body sizes don't spawn a cache entry each.
        let side = pointSize.rounded()
        let key = Self.scaledKey(urlString, Int(side))
        if let cached = scaled.object(forKey: key) { return cached }
        guard let original = images.object(forKey: urlString as NSString) else { return nil }

        // Normally pre-scaled off the main thread by `loadIfNeeded`; this is
        // the fallback for a size first asked for after the load.
        let resized = Self.resize(original, to: side, scale: 0)
        scaled.setObject(resized, forKey: key, cost: Self.cost(resized))
        return resized
    }

    private static func scaledKey(_ urlString: String, _ side: Int) -> NSString {
        "\(urlString)@\(side)" as NSString
    }

    private func store(_ image: UIImage, for urlString: String) {
        images.setObject(image, forKey: urlString as NSString, cost: Self.cost(image))
        scheduleBump()
    }

    /// One `generation` bump per short window rather than one per emoji.
    private func scheduleBump() {
        guard !bumpScheduled else { return }
        bumpScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.bumpScheduled = false
                self.generation &+= 1
            }
        }
    }

    private nonisolated static func cost(_ image: UIImage) -> Int {
        max(Int(image.size.width * image.scale * image.size.height * image.scale * 4), 1)
    }

    /// Aspect-fits into a square box; custom emoji aren't always square.
    /// `scale` 0 matches the screen so Retina emoji stay sharp.
    private nonisolated static func resize(_ image: UIImage, to side: CGFloat, scale: CGFloat) -> UIImage {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return image }
        let factor = min(side / size.width, side / size.height)
        let target = CGSize(width: size.width * factor, height: size.height * factor)

        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    /// Kicks off a load if needed. Returns immediately; the `@Observable`
    /// mutation re-renders whatever `Text` was showing the fallback shortcode.
    ///
    /// Pass the text's `pointSize` so the scaled copy is drawn off the main
    /// thread along with the load.
    func loadIfNeeded(_ urlString: String, pointSize: CGFloat? = nil) {
        guard images.object(forKey: urlString as NSString) == nil else { return }
        if let pointSize {
            requestedSides[urlString, default: []].insert(Int(pointSize.rounded()))
        }
        guard !loading.contains(urlString) else { return }
        guard let url = resolvedURL(urlString) else { return }

        loading.insert(urlString)
        // Emoji are drawn at text size and get redrawn again in `resize`, so
        // there is no reason to inflate Discourse's 72pt+ source art.
        let maxPixel = Self.sourceMaxPixel
        let screenScale = UITraitCollection.current.displayScale
        let displayScale = screenScale > 0 ? screenScale : 3
        Task { [weak self] in
            var loaded = RemoteImageMemoryCache.shared.image(for: url, atLeast: maxPixel)
            if loaded == nil {
                loaded = await RemoteImageDiskCache.shared.image(for: url, maxPixel: maxPixel)
                if let loaded {
                    RemoteImageMemoryCache.shared.insert(loaded, for: url, maxPixel: maxPixel)
                }
            }
            guard let self else { return }
            let sides = self.requestedSides.removeValue(forKey: urlString) ?? []
            if let loaded {
                let copies = await Task.detached(priority: .userInitiated) {
                    sides.map { side in
                        (side, Self.resize(loaded, to: CGFloat(side), scale: displayScale))
                    }
                }.value
                for (side, copy) in copies {
                    self.scaled.setObject(copy, forKey: Self.scaledKey(urlString, side), cost: Self.cost(copy))
                }
                self.store(loaded, for: urlString)
            }
            self.loading.remove(urlString)
        }
    }

    /// Comfortably above the largest text size emoji are drawn at.
    private static let sourceMaxPixel = 96

    /// Seeds an image directly, bypassing the network. For previews and tests.
    func inject(_ image: UIImage, for urlString: String) {
        store(image, for: urlString)
        // Cheaper than tracking which scaled keys belong to this url.
        scaled.removeAllObjects()
    }

    private func resolvedURL(_ raw: String) -> URL? {
        if raw.hasPrefix("http") { return URL(string: raw) }
        if raw.hasPrefix("//") { return URL(string: "https:" + raw) }
        if raw.hasPrefix("/") { return URL(string: raw, relativeTo: DiscourseConfig.baseURL)?.absoluteURL }
        // A bare name (no scheme, no path) is never a fetchable image — turning
        // it into a relative URL produced -1002 requests for strings like "gem".
        guard let url = URL(string: raw), url.scheme != nil else { return nil }
        return url
    }
}

// MARK: - Inline rendering

/// Style knobs so quotes and replies can render at a smaller scale without
/// duplicating every view.
struct PostTextMetrics {
    var bodySize: CGFloat = 16
    var lineSpacing: CGFloat = 6
    var textOpacity: Double = 0.88

    static let body = PostTextMetrics()
    static let reply = PostTextMetrics(bodySize: 14, lineSpacing: 5, textOpacity: 0.88)
    /// Quotes render one step down from their container.
    func nested() -> PostTextMetrics {
        PostTextMetrics(bodySize: max(12, bodySize - 2), lineSpacing: max(3, lineSpacing - 1), textOpacity: 0.75)
    }
}

enum PostInlineRenderer {
    /// A run of inlines becomes alternating attributed text and emoji images.
    /// Splitting is necessary because emoji can't live inside AttributedString.
    private enum Segment {
        case text(AttributedString)
        case emoji(url: String, shortcode: String)
    }

    static func text(
        for inlines: [PostInline],
        metrics: PostTextMetrics,
        emoji: EmojiImageStore
    ) -> Text {
        let segments = segments(for: inlines, metrics: metrics)

        // Interpolating `Text` values, rather than the `+` operator that iOS 26
        // deprecates. Interpolation of a `Text` (unlike a bare `Image`) is
        // supported, so inline emoji still splice into the wrapping run.
        return segments.reduce(Text("")) { accumulated, segment in
            switch segment {
            case .text(let attributed):
                return Text("\(accumulated)\(Text(attributed))")

            case .emoji(let url, let shortcode):
                if let image = emoji.image(for: url, pointSize: metrics.bodySize) {
                    // Baseline nudge keeps the glyph optically centred on the line.
                    let glyph = Text(Image(uiImage: image)).baselineOffset(-1)
                    return Text("\(accumulated)\(glyph)")
                }
                // Not loaded yet: show the shortcode so the sentence still reads.
                emoji.loadIfNeeded(url, pointSize: metrics.bodySize)
                var fallback = AttributedString(shortcode)
                fallback.foregroundColor = Theme.textMuted
                return Text("\(accumulated)\(Text(fallback))")
            }
        }
    }

    private static func segments(for inlines: [PostInline], metrics: PostTextMetrics) -> [Segment] {
        var segments: [Segment] = []
        var current = AttributedString()

        func flush() {
            if !current.characters.isEmpty { segments.append(.text(current)) }
            current = AttributedString()
        }

        for inline in inlines {
            switch inline {
            case .emoji(let url, let shortcode):
                flush()
                segments.append(.emoji(url: url, shortcode: shortcode))
            default:
                current.append(attributed(for: inline, metrics: metrics))
            }
        }
        flush()
        return segments
    }

    /// Non-emoji inlines map cleanly onto AttributedString runs.
    ///
    /// Text goes through `breakingLongTokens` first: a bare URL or hash has no
    /// break opportunity, and SwiftUI reports such a run as the view's minimum
    /// width, which pushes the entire screen sideways.
    private static func attributed(for inline: PostInline, metrics: PostTextMetrics) -> AttributedString {
        switch inline {
        case .text(let value):
            return AttributedString(value.breakingLongTokens())

        case .styled(let value, let style):
            var run = AttributedString(value.breakingLongTokens())
            if style.contains(.code) {
                run.font = .system(size: metrics.bodySize - 1, design: .monospaced)
                run.backgroundColor = Theme.hover
            } else {
                var font = Font.system(size: metrics.bodySize)
                if style.contains(.bold) { font = font.bold() }
                if style.contains(.italic) { font = font.italic() }
                run.font = font
            }
            if style.contains(.strikethrough) { run.strikethrougnStyleCompat() }
            return run

        case .link(let href, let children):
            var run = children.reduce(into: AttributedString()) { partial, child in
                partial.append(attributed(for: child, metrics: metrics))
            }
            if let url = resolvedLink(href) { run.link = url }
            run.foregroundColor = Theme.accent
            return run

        case .reference(let reference):
            // Flat fallback for the places that still render through a single
            // `Text` — table cells and summaries. Paragraphs with a reference go
            // through `PostReferenceTextView`, which draws the real capsule.
            var run = AttributedString(reference.textPrefix + reference.label)
            run.foregroundColor = reference.tint
            run.font = .system(size: metrics.bodySize, weight: .medium)
            if let url = resolvedLink(reference.href) { run.link = url }
            return run

        case .lineBreak:
            return AttributedString("\n")

        case .emoji(_, let shortcode):
            // Handled by `segments`; reachable only via nested link children.
            return AttributedString(shortcode)
        }
    }

    static func resolvedLink(_ raw: String) -> URL? {
        guard !raw.isEmpty else { return nil }
        if raw.hasPrefix("http") { return URL(string: raw) }
        if raw.hasPrefix("//") { return URL(string: "https:" + raw) }
        if raw.hasPrefix("/") { return URL(string: raw, relativeTo: DiscourseConfig.baseURL)?.absoluteURL }
        return URL(string: raw)
    }
}

private extension AttributedString {
    /// `strikethroughStyle` needs the NSAttributedString bridge on the
    /// SwiftUI attribute scope.
    mutating func strikethrougnStyleCompat() {
        self.strikethroughStyle = .single
    }
}

// MARK: - Content view

/// Renders a whole post body. `pollProvider` supplies the poll matching a
/// `pollPlaceholder`, so polls stay at their authored position in the text.
struct PostContentView: View {
    @Environment(\.postImageThumbnails) private var thumbnails
    let content: PostContent
    var metrics: PostTextMetrics = .body
    var onImageTap: ((PostImage) -> Void)?
    var pollProvider: ((String) -> AnyView?)?
    /// A tap on the body that wasn't aimed at anything in particular — the
    /// reply reader uses it to collapse.
    ///
    /// Attached per block rather than around the whole body: a block holding a
    /// reference badge renders through a `UIViewRepresentable`, and a SwiftUI
    /// tap around that cancels the touch before the text view can resolve the
    /// badge. Those blocks report their own background taps instead, so a tap
    /// on plain text still collapses wherever it lands.
    var onBackgroundTap: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Keyed by position, not `PostBlock.id`: a body never reorders, and
            // that id is built from the block's text on every diff — and isn't
            // unique (two paragraphs that start alike collide).
            ForEach(Array(groupedBlocks.enumerated()), id: \.offset) { _, item in
                switch item {
                case .block(let block):
                    PostBlockView(
                        block: block,
                        metrics: metrics,
                        onImageTap: onImageTap,
                        pollProvider: pollProvider,
                        onBackgroundTap: onBackgroundTap
                    )
                    .contentShape(Rectangle())
                    .gesture(
                        TapGesture().onEnded { onBackgroundTap?() },
                        isEnabled: onBackgroundTap != nil && !block.containsReference
                    )
                case .thumbnails(let images):
                    // A run of pictures in a reply: a wrapping grid of
                    // thumbnails rather than one full-width image per row.
                    FlowLayout(spacing: 6, hugsContent: true) {
                        ForEach(Array(images.enumerated()), id: \.offset) { _, image in
                            PostImageView(image: image) { onImageTap?(image) }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        // Through the environment rather than a parameter: videos can be nested
        // inside quotes, lists or details, and threading the list through every
        // container would mean touching each one.
        .environment(\.postVideoSiblings, content.videos)
        // Final backstop: user content can always surprise us, and one wide
        // block shouldn't be able to shift the whole screen sideways.
        .clampedToWidth()
    }

    private enum Item {
        case block(PostBlock)
        case thumbnails([PostImage])
    }

    /// In thumbnail mode, consecutive pictures (not stickers) become one grid.
    private var groupedBlocks: [Item] {
        guard thumbnails else { return content.blocks.map(Item.block) }
        var items: [Item] = []
        for block in content.blocks {
            if case .image(let image) = block, !PostImageView.isSticker(image) {
                if case .thumbnails(let run) = items.last {
                    items[items.count - 1] = .thumbnails(run + [image])
                } else {
                    items.append(.thumbnails([image]))
                }
            } else {
                items.append(.block(block))
            }
        }
        return items
    }
}

/// The same blocks as `PostContentView`, emitted as separate views rather
/// than inside one `VStack`.
///
/// For a long post inside the reader's `LazyVStack`: wrapped in a stack, the
/// whole body was a single lazy row, so opening a long topic laid out and drew
/// every paragraph, code block and image at once, and that one huge row was
/// re-measured as it scrolled. As separate rows the lazy stack only builds and
/// draws the blocks near the screen.
struct PostContentRows: View {
    let content: PostContent
    var metrics: PostTextMetrics = .body
    var onImageTap: ((PostImage) -> Void)?
    var pollProvider: ((String) -> AnyView?)?
    var onBackgroundTap: (() -> Void)?
    /// The gap `PostContentView` puts between blocks.
    var spacing: CGFloat = 14

    var body: some View {
        let videos = content.videos
        let last = content.blocks.count - 1
        ForEach(Array(content.blocks.enumerated()), id: \.offset) { index, block in
            PostBlockView(
                block: block,
                metrics: metrics,
                onImageTap: onImageTap,
                pollProvider: pollProvider,
                onBackgroundTap: onBackgroundTap
            )
            .contentShape(Rectangle())
            .gesture(
                TapGesture().onEnded { onBackgroundTap?() },
                isEnabled: onBackgroundTap != nil && !block.containsReference
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, index == last ? 0 : spacing)
            .environment(\.postVideoSiblings, videos)
            .clampedToWidth()
        }
    }
}

/// All videos in the enclosing post, so a video nested in a quote or list can
/// still page through the whole set in full screen.
private struct PostVideoSiblingsKey: EnvironmentKey {
    static let defaultValue: [PostVideo] = []
}

/// Post identity for the full-screen video chrome. Travels through the
/// environment for the same reason the sibling list does — videos nest inside
/// quotes, lists and details, so a parameter would need threading everywhere.
private struct PostVideoPresentationKey: EnvironmentKey {
    static let defaultValue: PostVideoPresentation? = nil
}

private struct PostVideoActionsKey: EnvironmentKey {
    static let defaultValue = PostVideoActions()
}

/// Whether inline video on this surface may play at all.
///
/// Scroll visibility isn't enough: a feed card stays "visible" to the scroll
/// view when a full-screen overlay is laid over it, or when the tab it lives in
/// is switched away from — the view is still mounted, just not on screen — and
/// the clip kept talking behind whatever the reader opened. Each host declares
/// whether it is the surface in front.
private struct MediaAutoplayKey: EnvironmentKey {
    static let defaultValue = true
}

/// Whether a post body's text takes long-press range selection (handles and
/// the system Copy / Look Up / Translate / Share menu). On for the reader's
/// first post; replies leave it off.
private struct PostTextSelectableKey: EnvironmentKey {
    static let defaultValue = false
}

/// Replies show their pictures as small square thumbnails (tap to open the
/// viewer); the first post keeps them full width. Stickers stay as they are.
private struct PostImageThumbnailsKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var postImageThumbnails: Bool {
        get { self[PostImageThumbnailsKey.self] }
        set { self[PostImageThumbnailsKey.self] = newValue }
    }
}

/// Actions the full-screen chrome invokes that the player can't perform itself.
struct PostVideoActions {
    /// Sends the like to the server; the local toggle is handled centrally.
    var remoteLike: (() -> Void)?
    var comment: (() -> Void)?
}

extension EnvironmentValues {
    var postVideoSiblings: [PostVideo] {
        get { self[PostVideoSiblingsKey.self] }
        set { self[PostVideoSiblingsKey.self] = newValue }
    }

    var postVideoPresentation: PostVideoPresentation? {
        get { self[PostVideoPresentationKey.self] }
        set { self[PostVideoPresentationKey.self] = newValue }
    }

    var postVideoActions: PostVideoActions {
        get { self[PostVideoActionsKey.self] }
        set { self[PostVideoActionsKey.self] = newValue }
    }

    var mediaAutoplayEnabled: Bool {
        get { self[MediaAutoplayKey.self] }
        set { self[MediaAutoplayKey.self] = newValue }
    }

    var postTextSelectable: Bool {
        get { self[PostTextSelectableKey.self] }
        set { self[PostTextSelectableKey.self] = newValue }
    }
}

struct PostBlockView: View {
    let block: PostBlock
    let metrics: PostTextMetrics
    var onImageTap: ((PostImage) -> Void)?
    var pollProvider: ((String) -> AnyView?)?
    /// Forwarded to `PostReferenceTextView`, the one renderer that has to
    /// report its own background taps.
    var onBackgroundTap: (() -> Void)?

    @Environment(EmojiImageStore.self) private var emoji
    /// Resolved to the nearest presentation host, so a badge tapped inside a
    /// full-screen cover opens its sheet *there* rather than behind the cover.
    @Environment(\.openPostReference) private var openPostReference
    @Environment(\.openURL) private var openURL
    @Environment(\.postTextSelectable) private var selectable

    var body: some View {
        switch block {
        case .paragraph(let inlines):
            inlineText(inlines)

        case .heading(let level, let inlines):
            let heading = PostInlineRenderer.text(for: inlines, metrics: metrics, emoji: emoji)
                .font(Theme.heading(headingSize(level), weight: .semibold))
                .foregroundStyle(Theme.text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
            // A heading is short: the system's copy of the whole line.
            if selectable {
                heading.textSelection(.enabled)
            } else {
                heading
            }

        case .image(let image):
            PostImageView(image: image) { onImageTap?(image) }

        case .video(let video):
            PostVideoView(video: video)

        case .embed(let embed):
            PostEmbedView(embed: embed)

        case .codeBlock(let language, let code):
            PostCodeBlockView(language: language, code: code)

        case .quote(let quote):
            PostQuoteView(quote: quote, metrics: metrics, onImageTap: onImageTap)

        case .blockquote(let blocks):
            PostBlockquoteView(blocks: blocks, metrics: metrics, onImageTap: onImageTap)

        case .list(let ordered, let items, let start):
            PostListView(ordered: ordered, items: items, start: start, metrics: metrics, onImageTap: onImageTap)

        case .table(let headers, let rows):
            PostTableView(headers: headers, rows: rows, metrics: metrics)

        case .details(let summary, let blocks):
            PostDetailsView(summary: summary, blocks: blocks, metrics: metrics, onImageTap: onImageTap)

        case .spoiler(let blocks):
            PostSpoilerView(blocks: blocks, metrics: metrics, onImageTap: onImageTap)

        case .onebox(let onebox):
            PostOneboxView(onebox: onebox)

        case .divider:
            Divider().overlay(Theme.divider)

        case .pollPlaceholder(let name):
            if let view = pollProvider?(name) {
                view
            }

        case .permission(let block):
            PostPermissionView(
                block: block,
                metrics: metrics,
                onImageTap: onImageTap
            )
        }
    }

    @ViewBuilder
    private func inlineText(_ inlines: [PostInline]) -> some View {
        if selectable || inlines.containsReference {
            // Badges are text attachments, which a SwiftUI `Text` can't hold —
            // see `PostReferenceTextView` for why this one paragraph shape gets
            // a UIKit renderer.
            PostReferenceTextView(
                inlines: inlines,
                metrics: metrics,
                onTapReference: { openPostReference($0) },
                onTapLink: { openURL($0) },
                // The paragraph owns every tap inside itself, so it has to
                // pass the uninteresting ones back out.
                onTapBackground: { onBackgroundTap?() },
                // Selectable text goes through TextKit too: a SwiftUI `Text`
                // only offers copying the whole paragraph, a `UITextView`
                // gives a real range with handles.
                selectable: selectable
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            PostInlineRenderer.text(for: inlines, metrics: metrics, emoji: emoji)
                .font(Theme.body(metrics.bodySize))
                .foregroundStyle(Theme.text.opacity(metrics.textOpacity))
                .lineSpacing(metrics.lineSpacing)
                // Order matters: the frame has to constrain the width *before*
                // `fixedSize` measures the height. Reversed, the text sizes to
                // its own ideal width first and overruns any inset container.
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .tint(Theme.accent)
        }
    }

    private func headingSize(_ level: Int) -> CGFloat {
        switch level {
        case 1: metrics.bodySize + 8
        case 2: metrics.bodySize + 5
        case 3: metrics.bodySize + 3
        default: metrics.bodySize + 1
        }
    }
}

// MARK: - Images

/// Reserves space from the HTML's width/height so the layout doesn't jump when
/// the image finishes loading.
struct PostImageView: View {
    let image: PostImage
    let onTap: () -> Void

    private var resolvedURL: URL? { PostInlineRenderer.resolvedLink(image.src) }
    private var isGIF: Bool { resolvedURL?.pathExtension.lowercased() == "gif" }
    private var isSVG: Bool { resolvedURL?.isSVG == true }

    /// Anything at or below this drawn width is a sticker or an inline badge
    /// rather than a picture, and gets none of the frame chrome — which is also
    /// what the site does, since its cooked CSS only rounds lightboxed images.
    private static let stickerWidth: CGFloat = 140

    /// The width the HTML asks for.
    ///
    /// Discourse cooks small uploads as plain `<img width="82" height="82">`
    /// with no lightbox, and the browser honours that under
    /// `.cooked img { max-width: 100% }`. Forcing every image to fill the column
    /// blew an 82×82 sticker up to four times its size, which is what "emoji
    /// 非常大" turned out to be: the sticker in t/106076 post 2 is an upload,
    /// `class="animated"`, not an emoji at all.
    private var declaredWidth: CGFloat? {
        guard let width = image.width, width > 0 else { return nil }
        return CGFloat(width)
    }

    private var isSticker: Bool { Self.isSticker(image) }

    static func isSticker(_ image: PostImage) -> Bool {
        guard let width = image.width, width > 0 else { return false }
        return CGFloat(width) <= stickerWidth
    }

    @Environment(\.postImageThumbnails) private var thumbnails
    static let thumbnailSide: CGFloat = 112

    var body: some View {
        if thumbnails, !isSticker {
            thumbnail
        } else {
            fullImage
        }
    }

    /// A reply's picture: a square crop; the viewer shows it whole.
    private var thumbnail: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let placeholder = Theme.hover.overlay {
            Image(systemName: "photo")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Theme.textFaint)
        }
        return Group {
            if isSVG, let url = resolvedURL {
                RemoteSVGImage(url: url, fill: true) { placeholder }
            } else {
                CachedRemoteImage(url: resolvedURL) { loaded in
                    loaded.resizable().scaledToFill()
                } placeholder: {
                    placeholder
                }
            }
        }
        .frame(width: Self.thumbnailSide, height: Self.thumbnailSide)
        .clipShape(shape)
        .overlay { shape.strokeBorder(Theme.divider, lineWidth: 1) }
        .overlay(alignment: .bottomTrailing) {
            if isGIF {
                Text("GIF")
                    .font(Theme.body(9, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(.black.opacity(0.55), in: Capsule())
                    .padding(5)
            }
        }
        .contentShape(shape)
        .onTapGesture(perform: onTap)
        .accessibilityLabel(image.alt ?? AppString("图片"))
        .accessibilityAddTraits(.isButton)
    }

    private var fullImage: some View {
        let shape = RoundedRectangle(cornerRadius: isSticker ? 4 : 10, style: .continuous)

        return Group {
            if isGIF, let url = resolvedURL {
                // GIFs must animate — CachedRemoteImage decodes a single frame.
                AnimatedGIFView(url: url)
            } else if isSVG, let url = resolvedURL {
                RemoteSVGImage(url: url) {
                    Theme.hover.overlay {
                        Image(systemName: "photo")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(Theme.textFaint)
                    }
                }
                // A web view has no size of its own. The server writes the
                // dimensions of its SVGs into the post; a square is the guess
                // for an outside one that has none.
                .aspectRatio(image.aspectRatio ?? 1, contentMode: .fit)
            } else {
                CachedRemoteImage(url: resolvedURL) { loaded in
                    loaded
                        .resizable()
                        .scaledToFit()
                } placeholder: {
                    Theme.hover.overlay {
                        Image(systemName: "photo")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(Theme.textFaint)
                    }
                }
            }
        }
        .aspectRatio(image.aspectRatio, contentMode: .fit)
        // An upper bound, so a big image still fills the column while a small
        // one stays its own size.
        .frame(maxWidth: declaredWidth ?? .infinity, alignment: .leading)
        .clipShape(shape)
        .overlay {
            if !isSticker {
                shape.strokeBorder(Theme.divider, lineWidth: 1)
            }
        }
        .contentShape(shape)
        .onTapGesture(perform: onTap)
        // Left-aligned in the column, like the browser's inline flow.
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityLabel(image.alt ?? AppString("图片"))
    }
}

// MARK: - Animated GIF

/// Displays an animated GIF (a `UIImageView` auto-animates a multi-frame
/// `UIImage`). Frames are downsampled to the drawn size and cached off the
/// main actor.
private struct AnimatedGIFView: View {
    let url: URL
    @State private var image: UIImage?
    @State private var measured: CGFloat = 0
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        ZStack {
            if let image {
                GIFImageView(image: image)
            } else {
                Theme.hover.overlay {
                    Image(systemName: "photo")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(Theme.textFaint)
                }
            }
        }
        // Measured so the frames are decoded at the size they're drawn — a
        // sticker shouldn't pay for 900px frames.
        .onGeometryChange(for: CGFloat.self) { proxy in
            max(proxy.size.width, proxy.size.height)
        } action: { side in
            // Only grow, and only meaningfully, so settling layout doesn't
            // trigger a second decode of every frame.
            guard side > 0, side > measured * 1.25 else { return }
            measured = side
        }
        .task(id: TaskKey(url: url, maxPixel: maxPixel)) {
            // Wait for the measurement; the geometry change re-runs this.
            guard let maxPixel else { return }
            let loaded = await AnimatedGIFStore.shared.load(url, maxPixel: maxPixel)
            if let loaded { image = loaded }
        }
        // A different GIF must not keep showing the previous one's frames.
        .onChange(of: url) { image = nil }
    }

    private struct TaskKey: Equatable {
        let url: URL
        let maxPixel: Int?
    }

    private var maxPixel: Int? {
        guard measured > 0 else { return nil }
        return AnimatedGIFStore.bucket(measured * displayScale)
    }
}

private struct GIFImageView: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> UIImageView {
        let view = UIImageView()
        view.contentMode = .scaleAspectFit
        view.clipsToBounds = true
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.defaultLow, for: .vertical)
        return view
    }

    func updateUIView(_ view: UIImageView, context: Context) {
        // SwiftUI calls this for any change around the view. Reassigning the
        // image restarts the animation from frame 0 and re-uploads it.
        if view.image !== image {
            view.image = image
            view.startAnimating()
        } else if !view.isAnimating {
            view.startAnimating()
        }
    }
}

@MainActor
final class AnimatedGIFStore {
    static let shared = AnimatedGIFStore()
    private let cache = NSCache<NSString, UIImage>()
    private var inFlight: [String: Task<UIImage?, Never>] = [:]

    /// A decoded GIF is frames × width × height × 4 bytes, so a handful of
    /// them used to be able to take hundreds of MB with only a count limit.
    private static let totalCostLimit = 40 * 1024 * 1024
    /// Anything bigger than this isn't cached; the view showing it holds it.
    private static let maxEntryCost = 15 * 1024 * 1024
    /// Upper bound on one GIF's decoded frames. Over it, frames are decoded
    /// smaller (never below `minPixel`) rather than all at full size.
    private nonisolated static let decodeBudget = 24 * 1024 * 1024
    private nonisolated static let maxPixelCap = 900
    private nonisolated static let minPixel = 160
    /// Long GIFs keep every n-th frame past this, with the skipped frames'
    /// delays folded in, so the timing is unchanged.
    private nonisolated static let maxFrames = 150

    private init() {
        cache.countLimit = 24
        cache.totalCostLimit = Self.totalCostLimit
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.cache.removeAllObjects() }
        }
    }

    /// Rounds a pixel size up to a coarse step, capped, so nearby widths share
    /// one decode.
    nonisolated static func bucket(_ pixels: CGFloat) -> Int {
        let step = 64
        let rounded = (Int(pixels.rounded(.up)) + step - 1) / step * step
        return min(max(rounded, step), maxPixelCap)
    }

    func load(_ url: URL, maxPixel: Int) async -> UIImage? {
        let key = "\(url.absoluteString)@\(maxPixel)"
        if let cached = cache.object(forKey: key as NSString) { return cached }
        if let existing = inFlight[key] { return await existing.value }

        let task = Task<UIImage?, Never> {
            // Through the disk cache, so a GIF isn't downloaded again on every
            // visit (or for every size it's shown at).
            guard let data = await RemoteImageDiskCache.shared.data(for: url) else { return nil }
            return await Task.detached(priority: .userInitiated) {
                Self.animatedImage(from: data, maxPixel: CGFloat(maxPixel))
            }.value
        }
        inFlight[key] = task
        let image = await task.value
        inFlight[key] = nil
        if let image {
            let cost = Self.cost(image)
            if cost <= Self.maxEntryCost {
                cache.setObject(image, forKey: key as NSString, cost: cost)
            }
        }
        return image
    }

    private static func cost(_ image: UIImage) -> Int {
        let frames = max(image.images?.count ?? 1, 1)
        let scale = image.scale
        let bytes = image.size.width * scale * image.size.height * scale * 4
        return max(Int(bytes) * frames, 1)
    }

    /// Builds an animated `UIImage` from GIF data, downsampling each frame.
    nonisolated static func animatedImage(from data: Data, maxPixel: CGFloat) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return prepared(UIImage(data: data))
        }
        let count = CGImageSourceGetCount(source)
        guard count > 1 else { return prepared(UIImage(data: data)) }

        let stride = max(1, Int((Double(count) / Double(maxFrames)).rounded(.up)))
        let frameCount = (count + stride - 1) / stride
        let pixel = budgetedPixel(source, requested: maxPixel, frames: frameCount)

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixel,
        ]

        var frames: [UIImage] = []
        frames.reserveCapacity(frameCount)
        var duration: Double = 0
        for index in Swift.stride(from: 0, to: count, by: stride) {
            // Every source frame's delay counts, kept or not.
            for skipped in index..<min(index + stride, count) {
                duration += frameDelay(source, skipped)
            }
            guard let cg = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) else { continue }
            frames.append(UIImage(cgImage: cg))
        }
        guard !frames.isEmpty else { return prepared(UIImage(data: data)) }
        return UIImage.animatedImage(with: frames, duration: duration)
    }

    private nonisolated static func prepared(_ image: UIImage?) -> UIImage? {
        guard let image else { return nil }
        return image.preparingForDisplay() ?? image
    }

    /// The requested edge, shrunk if all frames at that size would blow the
    /// per-GIF budget.
    private nonisolated static func budgetedPixel(_ source: CGImageSource, requested: CGFloat, frames: Int) -> CGFloat {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = CGFloat((properties?[kCGImagePropertyPixelWidth] as? Int) ?? 0)
        let height = CGFloat((properties?[kCGImagePropertyPixelHeight] as? Int) ?? 0)
        let longest = max(width, height)
        guard longest > 0 else { return requested }
        // Thumbnails never upscale, so the drawn edge is the smaller of the two.
        let edge = min(requested, longest)
        let aspect = min(width, height) / longest
        let bytes = edge * edge * aspect * 4 * CGFloat(frames)
        guard bytes > CGFloat(decodeBudget) else { return requested }
        let fitted = (CGFloat(decodeBudget) / (aspect * 4 * CGFloat(frames))).squareRoot()
        return max(fitted.rounded(.down), min(CGFloat(minPixel), edge))
    }

    private nonisolated static func frameDelay(_ source: CGImageSource, _ index: Int) -> Double {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        let unclamped = gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double
        let clamped = gif?[kCGImagePropertyGIFDelayTime] as? Double
        let delay = unclamped ?? clamped ?? 0.1
        // Browsers clamp very short delays to ~0.1s.
        return delay < 0.02 ? 0.1 : delay
    }
}

// MARK: - Video

/// Whether post videos play muted. Shared so the choice persists as the user
/// scrolls between videos and in and out of full screen, matching Reddit.
@MainActor
@Observable
final class VideoMuteState {
    static let shared = VideoMuteState()
    var isMuted = true
    /// True while a full-screen player or image viewer is up.
    ///
    /// A `fullScreenCover` doesn't unmount what it covers, and the covered
    /// scroll view keeps calling its cards visible, so the card the reader
    /// tapped went on playing *underneath* the player — audible over every
    /// video they then swiped to. Every inline surface consults this; the
    /// presenter sets it.
    var isFullScreenActive = false
}

/// Shown while a video has been told to play but has no frames yet.
///
/// Two waits hide behind this, and both are real: resolving the HLS rendition
/// (`AnyVideoResolver`, one request) and then buffering it. Before this the card
/// just sat on its poster, or on black in full screen, with nothing to say.
struct VideoLoadingIndicator: View {
    var size: CGFloat = 22

    var body: some View {
        ProgressView()
            .progressViewStyle(.circular)
            .controlSize(.regular)
            .tint(.white)
            .frame(width: size, height: size)
            .padding(12)
            .background(.black.opacity(0.32), in: Circle())
            // Purely informational, and it must never eat the tap that opens
            // full screen or toggles the chrome.
            .allowsHitTesting(false)
            .transition(.opacity)
    }
}

/// Tracks whether a player is *waiting* — told to play with nothing to show.
///
/// `.waitingToPlayAtSpecifiedRate` is the precise signal, covering both an empty
/// buffer and a stall; `status == .readyToPlay` only says the asset was
/// understood. Deliberately not "anything other than `.playing`": that includes
/// `.paused`, which would leave a spinner sitting on top of a video the reader
/// paused on purpose.
@MainActor
func observeBuffering(
    _ player: AVPlayer,
    onChange: @escaping @MainActor (Bool) -> Void
) -> NSKeyValueObservation {
    player.observe(\.timeControlStatus, options: [.initial, .new]) { player, _ in
        let isWaiting = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        Task { @MainActor in onChange(isWaiting) }
    }
}

/// First frames, generated on demand and cached by video URL.
///
/// Discourse's `video-placeholder-container` on nodeloc never carries
/// `data-thumbnail-src` — checked across every video topic on the site — so
/// there is no server-side poster to fetch. The frame is decoded locally
/// instead, which also guarantees it matches the video exactly.
@MainActor
@Observable
final class VideoPosterStore {
    static let shared = VideoPosterStore()

    /// A decoded 1080×1920 frame is ~8 MB, so this was the app's largest
    /// unbounded allocation: scrolling a feed of video cards grew it without
    /// limit. NSCache evicts under pressure; the aspect index below is kept
    /// separately because it is tiny and worth surviving eviction.
    private let frames = NSCache<NSString, UIImage>()
    /// Width ÷ height. Kept out of the image cache so a card that scrolls away
    /// and back is sized correctly on sight even if its frame was evicted —
    /// otherwise it would flash at the default ratio and resize.
    private var aspects: [String: CGFloat] = [:]
    private var inFlight: Set<String> = []
    /// `@Observable` tracks stored properties, and an `NSCache` mutates behind
    /// its own reference — so storing a frame would not re-render the view
    /// waiting for it. Reads touch this; writes bump it.
    private var generation = 0

    private init() {
        frames.countLimit = 24
        frames.totalCostLimit = 64 * 1024 * 1024
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.frames.removeAllObjects() }
        }
    }

    func frame(for src: String) -> UIImage? {
        _ = generation
        return frames.object(forKey: src as NSString)
    }

    func aspect(for src: String) -> CGFloat? { aspects[src] }

    func loadIfNeeded(_ src: String, url: URL) {
        guard frames.object(forKey: src as NSString) == nil, !inFlight.contains(src) else { return }
        inFlight.insert(src)
        Task {
            if let image = await Self.firstFrame(of: url) {
                // The generated frame already has the display orientation
                // applied, so its own size is the aspect ratio — no second
                // round trip to read the track.
                if image.size.height > 0 {
                    aspects[src] = image.size.width / image.size.height
                }
                let cost = Int(image.size.width * image.scale * image.size.height * image.scale * 4)
                frames.setObject(image, forKey: src as NSString, cost: max(cost, 1))
                generation &+= 1
            }
            inFlight.remove(src)
        }
    }

    /// Decodes a frame just after t=0. Exactly zero can land on a black or
    /// incomplete frame in some encodings, so sample slightly in.
    private static func firstFrame(of url: URL) async -> UIImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        // Without this the generator snaps to the nearest keyframe, which can
        // be seconds away from the requested time.
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.3, preferredTimescale: 600)
        generator.appliesPreferredTrackTransform = true
        // The poster is only ever drawn at card size, so ask the generator for
        // a scaled frame rather than decoding the video's full resolution — a
        // 4K clip would otherwise cost ~33 MB for a still nobody sees at 4K.
        generator.maximumSize = CGSize(width: posterMaxPixel, height: posterMaxPixel)
        let time = CMTime(seconds: 0.05, preferredTimescale: 600)
        guard let cgImage = try? await generator.image(at: time).image else { return nil }
        return UIImage(cgImage: cgImage)
    }

    /// Generous enough for a full-width card on a 3x phone.
    private static let posterMaxPixel: CGFloat = 1200
}

/// Inline video: autoplays muted while on screen, tap to go full screen.
///
/// Sized by the video's own aspect ratio, like Reddit — a portrait clip should
/// stand tall rather than sit letterboxed in a short landscape box. Only the
/// extremes are clamped, so nothing degenerates into a sliver or eats a whole
/// screen and a half.
struct PostVideoView: View {
    let video: PostVideo

    @State private var player: AVPlayer?
    @State private var isVisible = false
    @State private var isPresentingFullScreen = false
    /// Removed on teardown; see `FeedVideoTile.endObserver`.
    @State private var endObserver: NSObjectProtocol?
    /// See `FeedVideoTile.isPlaybackAllowed`.
    @State private var isPlaybackAllowed = false
    @State private var bufferObservation: NSKeyValueObservation?
    @State private var isBuffering = false
    @Environment(VideoMuteState.self) private var mute
    @Environment(VideoPosterStore.self) private var posters
    @Environment(\.postVideoSiblings) private var siblings
    @Environment(\.postVideoPresentation) private var presentation
    @Environment(\.postVideoActions) private var actions
    @Environment(\.mediaAutoplayEnabled) private var autoplayEnabled
    @Environment(\.scenePhase) private var scenePhase

    private let shape = RoundedRectangle(cornerRadius: Theme.cornerMedium, style: .continuous)

    /// Used only until the clip's real dimensions are known.
    static let defaultAspect: CGFloat = 16.0 / 9.0
    /// Taller than 4:5 gets cropped; Reddit clamps portrait media the same way
    /// so one clip can't push the entire post off screen.
    static let minAspect: CGFloat = 0.8
    /// Cinematic letterboxes stay watchable instead of becoming a strip.
    static let maxAspect: CGFloat = 2.4

    /// Comes from the shared store, so the card is the right shape the moment
    /// the frame is known — and stays that shape when it scrolls back in.
    private var aspect: CGFloat {
        guard let known = posters.aspect(for: video.src) else { return Self.defaultAspect }
        return min(max(known, Self.minAspect), Self.maxAspect)
    }

    var body: some View {
        Color.clear
            .aspectRatio(aspect, contentMode: .fit)
            .frame(maxWidth: .infinity)
            // Poster sits underneath so the card is never blank while the
            // player buffers its first frame.
            .background { poster }
            .overlay { surface }
            .clipShape(shape)
            .overlay { if showsLoading { VideoLoadingIndicator() } }
            .overlay { shape.strokeBorder(Theme.divider, lineWidth: 1) }
            .overlay(alignment: .topTrailing) { muteButton }
            .contentShape(shape)
            .onTapGesture { isPresentingFullScreen = true }
            .accessibilityLabel("视频，点击全屏播放")
            // Autoplay only while actually on screen; a low threshold starts
            // playback as the video scrolls into view rather than after.
            .onScrollVisibilityChange(threshold: 0.35) { visible in
                isVisible = visible
                updatePlayback()
            }
            .onChange(of: mute.isMuted) { _, muted in player?.isMuted = muted }
            .onChange(of: isPresentingFullScreen) { _, _ in updatePlayback() }
            .onChange(of: autoplayEnabled) { _, _ in updatePlayback() }
            .onChange(of: scenePhase) { _, _ in updatePlayback() }
            // Settles the card's shape as early as possible, before any player
            // exists — a video block that is off screen still gets sized, so
            // scrolling to it doesn't jump.
            .task { await loadPoster() }
            .task { await preparePlayer() }
            .onChange(of: mute.isFullScreenActive) { _, _ in updatePlayback() }
            .onDisappear {
                if let endObserver {
                    NotificationCenter.default.removeObserver(endObserver)
                }
                endObserver = nil
                bufferObservation?.invalidate()
                bufferObservation = nil
                player?.pause()
                player = nil
            }
            // Same presenter the feed and node list use, so the player is
            // identical wherever it is opened from.
            .postVideoFullScreen(
                video: fullScreenVideo,
                presentation: presentation,
                siblings: siblings,
                onRemoteLike: actions.remoteLike,
                // Replying happens in the post behind this cover.
                onComment: { actions.comment?() }
            )
    }

    /// Bridges the bool the tap gesture sets to the item the presenter wants.
    private var fullScreenVideo: Binding<PostVideo?> {
        Binding(
            get: { isPresentingFullScreen ? video : nil },
            set: { isPresentingFullScreen = $0 != nil }
        )
    }

    @ViewBuilder
    private var surface: some View {
        if let player {
            // `VideoPlayer`'s own controls would fight the tap-to-fullscreen
            // gesture, so the inline surface is a bare player layer.
            InlineVideoSurface(player: player)
        }
    }

    private var muteButton: some View {
        Button {
            mute.isMuted.toggle()
        } label: {
            Image(systemName: mute.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(.black.opacity(0.5), in: Circle())
        }
        .buttonStyle(.pressable)
        .padding(10)
        .accessibilityLabel(mute.isMuted ? AppString("取消静音") : AppString("静音"))
    }

    /// Server thumbnail when there is one, otherwise the clip's own first frame.
    ///
    /// Core only sets `data-thumbnail-src` when an upload exists whose filename
    /// is the video's SHA1 (`pretty_text.rb#add_video_placeholder_image`), i.e.
    /// when the *poster was uploaded alongside the video*. Web-composed posts
    /// have no such upload, so in practice existing posts have none. This app's
    /// own composer does upload one (`uploadVideoPoster`), so its posts will.
    @ViewBuilder
    private var poster: some View {
        if let posterSrc = video.posterSrc,
           let url = PostInlineRenderer.resolvedLink(posterSrc) {
            CachedRemoteImage(url: url) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                generatedPoster
            }
        } else {
            generatedPoster
        }
    }

    @ViewBuilder
    private var generatedPoster: some View {
        if let frame = posters.frame(for: video.src) {
            // Fill, matching the player layer's `.resizeAspectFill`, so the
            // still and the first played frame line up pixel for pixel.
            Image(uiImage: frame)
                .resizable()
                .scaledToFill()
        } else {
            placeholderBackground
        }
    }

    private var placeholderBackground: some View {
        LinearGradient(
            colors: [Theme.neutral800.opacity(0.9), Theme.neutral900.opacity(0.95)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    /// Decodes the first frame, which also settles the card's shape. Runs on
    /// `task`, before and independently of the player, so the layout is right
    /// as early as possible and survives the player teardown on scroll-away.
    private func loadPoster() async {
        guard let url = await AnyVideoResolver.shared.playableURL(for: video) else { return }
        posters.loadIfNeeded(video.src, url: url)
    }

    private func preparePlayer() async {
        // Prefer the transcoded stream; see `AnyVideoResolver`.
        guard player == nil, let url = await AnyVideoResolver.shared.playableURL(for: video) else { return }
        let asset = AVURLAsset(url: url)
        let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        player.isMuted = mute.isMuted
        // Inline videos loop; short clips otherwise freeze on a black frame.
        player.actionAtItemEnd = .none
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: player.currentItem,
            queue: .main
        ) { _ in
            Task { @MainActor in
                player.seek(to: .zero)
                if isPlaybackAllowed { player.play() }
            }
        }
        bufferObservation = observeBuffering(player) { isBuffering = $0 }
        self.player = player
        updatePlayback()
    }

    /// See `FeedVideoTile.showsLoading`.
    private var showsLoading: Bool {
        guard isPlaybackAllowed else { return false }
        return player == nil || isBuffering
    }

    private func updatePlayback() {
        guard let player else { return }
        // Full screen owns its own player, so the inline one steps aside to
        // avoid two audio tracks. `autoplayEnabled` is the same idea one level
        // up: an overlay or another tab in front means this card is off screen
        // even though the scroll view still calls it visible.
        let shouldPlay = isVisible
            && autoplayEnabled
            && !isPresentingFullScreen
            && !mute.isFullScreenActive
            && scenePhase == .active
        isPlaybackAllowed = shouldPlay
        if shouldPlay {
            player.isMuted = mute.isMuted
            player.play()
        } else {
            player.pause()
        }
    }
}

// MARK: - Shared full-screen presentation

/// Everything the full-screen player needs, derived from a `Post` in one place.
///
/// Every entry point — post detail, home feed, node card — goes through this,
/// so the player is identical wherever it is opened from. Assembling the
/// context per call site is how the three copies drifted: the feed's lost the
/// node avatar and left the node button dead.
@MainActor
struct PostVideoPresentation {
    let post: Post
    /// Resolved node, for the header's logo and colour. Falls back to whatever
    /// `post.node` carries when the catalog hasn't answered yet.
    var node: SidebarNodeSummary?
    /// Author from the loaded topic, when there is one. The list only knows the
    /// last poster, so the post detail can supply a better value.
    var author: UserProfileTarget?
    /// Reply count from the loaded topic, which is more accurate than the
    /// list's `posts_count - 1`.
    var commentCount: Int?

    func context(app: AppState) -> PostVideoContext {
        PostVideoContext(
            // Resolved name first: a topic opened from a link carries no node
            // of its own, so `post.node` alone left this header blank.
            nodeName: node?.name ?? post.node,
            nodeLogoURL: node?.logoURL,
            nodeColorHex: node?.colorHex,
            title: post.title,
            authorUsername: author?.username ?? post.authorUsername,
            authorAvatarURL: author?.avatarURL ?? post.avatarURL,
            likeCount: app.voteCount(post),
            isLiked: app.isLiked(post),
            commentCount: commentCount ?? post.comments,
            shareURL: DiscourseConfig.baseURL.appending(path: "t/topic/\(post.id)"),
            // Through `app`, so a vote cast here and one cast on the card behind
            // agree immediately.
            voteScore: app.voteScore(for: post),
            voteDirection: app.voteDirection(for: post),
            canVoteDown: post.canVoteDown
        )
    }

    var profileTarget: UserProfileTarget? {
        author ?? post.authorProfileTarget
    }
}

/// Presents `PostVideoPager` with chrome derived from a `Post`.
///
/// A view modifier rather than a plain view so the three call sites share the
/// presentation *and* its wiring, not just the player.
struct PostVideoFullScreen: ViewModifier {
    @Binding var video: PostVideo?
    let presentation: PostVideoPresentation?
    /// Siblings, when the post's other videos are known. The feed only knows
    /// the one on the card.
    var siblings: [PostVideo] = []
    /// Sends the like to the server. Only the post detail can: liking needs the
    /// *first post's* id, which a list item doesn't carry. Elsewhere the local
    /// toggle still happens, and the like syncs when the post is opened.
    var onRemoteLike: (() -> Void)?
    /// Opens the post — the only action the player can't perform in place.
    var onComment: (() -> Void)?

    @Environment(AppState.self) private var app

    func body(content: Content) -> some View {
        content.fullScreenCover(item: $video) { current in
            // Claims audio while the cover is up: whatever was playing inline
            // behind it is still mounted and would otherwise keep going, over
            // the top of every video the reader then swipes to.
            //
            // Driven by the *cover's* lifecycle, not the presenter's. A feed
            // card can scroll out and be destroyed while the player is open,
            // and a flag set from there would never be cleared — leaving
            // autoplay dead for the rest of the session.
            claimingAudio {
                if let presentation {
                    let list = siblings.isEmpty ? [current] : siblings
                    PostVideoPager(
                        videos: list,
                        startingAt: list.firstIndex { $0.src == current.src } ?? 0,
                        context: presentation.context(app: app),
                        topicID: presentation.post.id,
                        onLike: {
                            let wasLiked = app.isLiked(presentation.post)
                            app.toggleLike(presentation.post)
                            if !wasLiked { onRemoteLike?() }
                        },
                        onComment: {
                            video = nil
                            onComment?()
                        },
                        onVote: { direction, reaction in
                            app.castVote(direction, on: presentation.post, reaction: reaction)
                        },
                        onRepost: {
                            video = nil
                            app.startRepost(
                                of: presentation.post,
                                url: presentation.post.topicURL,
                                author: presentation.profileTarget?.username
                            )
                        },
                        onReport: nil,
                        node: presentation.node,
                        author: presentation.profileTarget
                    ) {
                        video = nil
                    }
                }
            }
        }
    }
}

/// Marks its content as the owner of media audio while it is on screen.
@MainActor
func claimingAudio<Content: View>(@ViewBuilder content: () -> Content) -> some View {
    content()
        .onAppear { VideoMuteState.shared.isFullScreenActive = true }
        .onDisappear { VideoMuteState.shared.isFullScreenActive = false }
}

/// Presents `PostImageViewer` with the same chrome the video player uses.
struct PostImageFullScreen: ViewModifier {
    @Binding var images: [PostImage]
    @Binding var selection: Int
    let presentation: PostVideoPresentation?
    var onRemoteLike: (() -> Void)?
    var onComment: (() -> Void)?

    @Environment(AppState.self) private var app

    func body(content: Content) -> some View {
        content.fullScreenCover(isPresented: isPresented) {
            claimingAudio {
            PostImageViewer(
                images: images,
                selection: $selection,
                context: presentation?.context(app: app),
                topicID: presentation?.post.id,
                node: presentation?.node,
                author: presentation?.profileTarget,
                onLike: presentation.map { presentation in
                    {
                        let wasLiked = app.isLiked(presentation.post)
                        app.toggleLike(presentation.post)
                        if !wasLiked { onRemoteLike?() }
                    }
                },
                onComment: onComment.map { action in
                    {
                        images = []
                        action()
                    }
                },
                onVote: presentation.map { presentation in
                    { direction, reaction in
                        app.castVote(direction, on: presentation.post, reaction: reaction)
                    }
                },
                onRepost: presentation.map { presentation in
                    {
                        images = []
                        app.startRepost(
                            of: presentation.post,
                            url: presentation.post.topicURL,
                            author: presentation.profileTarget?.username
                        )
                    }
                }
            ) {
                images = []
            }
            // Clear, so the viewer's own dimming layer is all there is — the
            // drag-to-dismiss fade then reveals the reader behind the image.
            .presentationBackground(.clear)
            }
        }
    }

    private var isPresented: Binding<Bool> {
        Binding(
            get: { !images.isEmpty },
            set: { if !$0 { images = [] } }
        )
    }
}

extension View {
    /// Full-screen images with the standard chrome. See `PostImageFullScreen`.
    func postImageFullScreen(
        images: Binding<[PostImage]>,
        selection: Binding<Int>,
        presentation: PostVideoPresentation?,
        onRemoteLike: (() -> Void)? = nil,
        onComment: (() -> Void)? = nil
    ) -> some View {
        modifier(PostImageFullScreen(
            images: images,
            selection: selection,
            presentation: presentation,
            onRemoteLike: onRemoteLike,
            onComment: onComment
        ))
    }

    /// Full-screen video with the standard chrome. See `PostVideoFullScreen`.
    func postVideoFullScreen(
        video: Binding<PostVideo?>,
        presentation: PostVideoPresentation?,
        siblings: [PostVideo] = [],
        onRemoteLike: (() -> Void)? = nil,
        onComment: (() -> Void)? = nil
    ) -> some View {
        modifier(PostVideoFullScreen(
            video: video,
            presentation: presentation,
            siblings: siblings,
            onRemoteLike: onRemoteLike,
            onComment: onComment
        ))
    }
}

/// A topic's video in a feed card: autoplays muted while it holds the screen,
/// pauses as soon as it doesn't. Tapping falls through to the card's own button,
/// which opens the post — the full-screen player lives there.
struct FeedVideoTile: View {
    let url: URL
    /// Discourse's topic thumbnail, shown until the first frame decodes.
    var posterURL: URL?
    /// Length in seconds and width ÷ height, when the list already knows them
    /// (`card_media`): the badge shows at once and the card keeps its shape
    /// from the first frame instead of resizing when the video decodes.
    var duration: Double? = nil
    var knownAspect: CGFloat? = nil
    /// When set, tapping plays full screen instead of falling through to the
    /// card. Unset means the card handles the tap and opens the post.
    var onTap: (() -> Void)?

    @State private var player: AVPlayer?
    @State private var isVisible = false
    /// Uploads get deleted while the cooked HTML keeps referencing them — a
    /// real case on nodeloc. A dead URL falls back to the poster instead of
    /// showing a black rectangle and a mute button that does nothing.
    @State private var isUnplayable = false
    @State private var statusObservation: NSKeyValueObservation?
    @State private var bufferObservation: NSKeyValueObservation?
    @State private var isBuffering = false
    /// Token for the loop observer, so it can be removed. Left registered, its
    /// closure keeps the player alive and restarts it on every loop — audio
    /// from a card nobody can see any more.
    @State private var endObserver: NSObjectProtocol?
    /// The last playback decision, mirrored into state on purpose.
    ///
    /// The loop closure captures a *copy* of this view, and a copy's
    /// `@Environment` values are frozen at capture time — reading them there
    /// would let the end of a clip resume audio on rules that no longer hold.
    /// `@State` is a reference to a box, so this reads the current answer.
    @State private var isPlaybackAllowed = false
    @Environment(VideoMuteState.self) private var mute
    @Environment(VideoPosterStore.self) private var posters
    @Environment(\.mediaAutoplayEnabled) private var autoplayEnabled
    @Environment(\.scenePhase) private var scenePhase

    private let shape = RoundedRectangle(cornerRadius: Theme.cornerLarge, style: .continuous)

    /// Width ÷ height, from the decoded first frame. Matches the feed's image
    /// clamps so a video card and a photo card of the same shape agree.
    private var aspect: CGFloat {
        guard let known = knownAspect ?? posters.aspect(for: url.absoluteString) else {
            return 1 / Theme.FeedMedia.defaultAspect
        }
        return min(max(known, 1 / Theme.FeedMedia.maxAspect), 1 / Theme.FeedMedia.minAspect)
    }

    var body: some View {
        Color.clear
            .aspectRatio(aspect, contentMode: .fit)
            .frame(maxWidth: .infinity)
            .background { poster }
            .overlay { surface }
            .clipShape(shape)
            .overlay { if showsLoading { VideoLoadingIndicator() } }
            .overlay(alignment: .bottomTrailing) {
                if !isUnplayable { muteButton }
            }
            .overlay(alignment: .bottomLeading) { durationBadge }
            .overlay {
                // Low Data Mode doesn't autoplay: a play mark says it's a video.
                if NetworkReachability.shared.isConstrained, player?.timeControlStatus != .playing, !isUnplayable {
                    Image(systemName: "play.fill")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 48, height: 48)
                        .background(.black.opacity(0.5), in: Circle())
                        .allowsHitTesting(false)
                }
            }
            // Only one card can be centred, so a stricter threshold than the
            // post detail's: this decides which of several cards has focus.
            .onScrollVisibilityChange(threshold: 0.6) { visible in
                isVisible = visible
                updatePlayback()
            }
            .contentShape(shape)
            .onTapGesture { if !isUnplayable { onTap?() } }
            .onChange(of: mute.isMuted) { _, muted in player?.isMuted = muted }
            .onChange(of: autoplayEnabled) { _, _ in updatePlayback() }
            .onChange(of: mute.isFullScreenActive) { _, _ in updatePlayback() }
            .onChange(of: scenePhase) { _, _ in updatePlayback() }
            .task { await preparePlayer() }
            .onDisappear(perform: teardown)
    }

    /// Only while the reader is looking at this card: one that scrolled away is
    /// not loading, it's paused. `player == nil` covers the stream lookup, which
    /// happens before there is anything to observe.
    private var showsLoading: Bool {
        guard !isUnplayable, isVisible else { return false }
        return player == nil || isBuffering
    }

    private func teardown() {
        statusObservation?.invalidate()
        statusObservation = nil
        bufferObservation?.invalidate()
        bufferObservation = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = nil
        player?.pause()
        player = nil
    }

    @ViewBuilder
    private var surface: some View {
        if let player, !isUnplayable {
            InlineVideoSurface(player: player)
        }
    }

    @ViewBuilder
    private var poster: some View {
        if let frame = posters.frame(for: url.absoluteString) {
            Image(uiImage: frame).resizable().scaledToFill()
        } else if let posterURL {
            CachedRemoteImage(url: posterURL) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                Theme.neutral300
            }
        } else {
            Theme.neutral300
        }
    }

    @ViewBuilder
    private var durationBadge: some View {
        if let duration, duration > 0 {
            let total = Int(duration.rounded())
            FeedMediaBadge(
                systemImage: "play.fill",
                text: total >= 3600
                    ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
                    : String(format: "%d:%02d", total / 60, total % 60)
            )
            .padding(10)
            .allowsHitTesting(false)
        }
    }

    /// Sits inside the card's tap target, so it needs its own hit testing to
    /// toggle sound without also opening the post.
    private var muteButton: some View {
        Button {
            mute.isMuted.toggle()
        } label: {
            Image(systemName: mute.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(.black.opacity(0.5), in: Circle())
        }
        .buttonStyle(.pressable)
        .padding(10)
    }

    private func preparePlayer() async {
        guard player == nil else { return }
        // The topic's `topic_video_url` is the original upload. Playing it
        // directly is what every other surface stopped doing: the HLS rendition
        // is adaptive and answered reliably where the original intermittently
        // 404s, which is what left cards sitting on their poster.
        guard let playable = await AnyVideoResolver.shared.playableURL(forUpload: url) else { return }
        // Keyed by the original URL so the card's aspect ratio stays stable,
        // but decoded from the stream that actually exists.
        posters.loadIfNeeded(url.absoluteString, url: playable)
        let item = AVPlayerItem(url: playable)
        let player = AVPlayer(playerItem: item)
        player.isMuted = mute.isMuted
        player.actionAtItemEnd = .none
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { _ in
            Task { @MainActor in
                player.seek(to: .zero)
                // Looping must not override the reasons this card was stopped;
                // otherwise the end of a clip resurrects audio behind an
                // overlay or a full-screen player.
                if isPlaybackAllowed { player.play() }
            }
        }
        bufferObservation = observeBuffering(player) { isBuffering = $0 }
        // A 404 surfaces here, not as a thrown error.
        statusObservation = item.observe(\.status) { item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor in
                isUnplayable = true
                player.pause()
            }
        }
        self.player = player
        updatePlayback()
    }

    private func updatePlayback() {
        guard let player, !isUnplayable else { return }
        // Muted autoplay, except in Low Data Mode, where the reader asked
        // apps not to spend data on their own (a tap still plays it full screen).
        let shouldPlay = isVisible
            && !NetworkReachability.shared.isConstrained
            && autoplayEnabled
            && !mute.isFullScreenActive
            && scenePhase == .active
        isPlaybackAllowed = shouldPlay
        if shouldPlay {
            player.isMuted = mute.isMuted
            player.play()
        } else {
            player.pause()
        }
    }
}

/// A plain `AVPlayerLayer`. `VideoPlayer` would add controls that swallow the
/// tap used to enter full screen.
struct InlineVideoSurface: UIViewRepresentable {
    let player: AVPlayer
    /// `.resizeAspectFill` inline (the card is already the right shape) and
    /// `.resizeAspect` full screen, where the layer letterboxes and centres the
    /// frame for us. That centring matters: the representable has no intrinsic
    /// size, so a SwiftUI `.aspectRatio` on it has nothing to measure.
    var gravity: AVLayerVideoGravity = .resizeAspectFill
    /// Told (on the main actor) once the layer has a frame to show, and again
    /// with false if it loses it, so a cover can stand in until then.
    var onReadyForDisplay: ((Bool) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = gravity
        if let onReadyForDisplay {
            context.coordinator.observation = view.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { layer, _ in
                let ready = layer.isReadyForDisplay
                Task { @MainActor in onReadyForDisplay(ready) }
            }
        }
        // A UIView takes touches by default and would win hit-testing against
        // the SwiftUI tap gesture behind it, so tapping the video did nothing.
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: PlayerLayerView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
        if view.playerLayer.videoGravity != gravity { view.playerLayer.videoGravity = gravity }
    }

    static func dismantleUIView(_ view: PlayerLayerView, coordinator: Coordinator) {
        coordinator.observation?.invalidate()
        coordinator.observation = nil
    }

    final class Coordinator {
        var observation: NSKeyValueObservation?
    }

    final class PlayerLayerView: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}

// MARK: - Full screen

/// The post a full-screen video belongs to, used to draw the chrome around it.
/// Passed in rather than read from the environment so the pager stays usable
/// from anywhere a video can appear.
nonisolated struct PostVideoContext: Equatable {
    var nodeName: String
    var nodeLogoURL: URL?
    var nodeColorHex: String?
    var title: String
    var authorUsername: String?
    var authorAvatarURL: URL?
    var likeCount: Int
    var isLiked: Bool
    var commentCount: Int
    var shareURL: URL?
    /// discourse-vote on the topic's first post. Nil score means voting doesn't
    /// apply to that node, and the bar falls back to a plain like — the same
    /// rule the reader's OP bar follows.
    var voteScore: Int?
    var voteCount: Int? = nil
    var voteDirection: VoteDirection = .none
    var canVoteUp: Bool = false
    var canVoteDown: Bool = false

    var nodeLetter: String {
        let stripped = nodeName.hasPrefix("n/") ? String(nodeName.dropFirst(2)) : nodeName
        return String(stripped.prefix(1)).uppercased()
    }

    var authorLetter: String {
        String((authorUsername ?? nodeName).prefix(1)).uppercased()
    }
}

/// Playback state for the page currently on screen.
///
/// The transport row is drawn by the pager, below the caption, but the player
/// lives inside the page. This carries state between them so the two aren't
/// forced into the same view.
@MainActor
@Observable
final class VideoTransportState {
    var isPlaying = true
    var progress: Double = 0
    var duration: Double = 0
    var isScrubbing = false
    /// Set by the active page; the transport row drives the player through it.
    var seek: ((Double) -> Void)?
    var togglePlayback: (() -> Void)?

    func reset() {
        isPlaying = true
        progress = 0
        duration = 0
        isScrubbing = false
        seek = nil
        togglePlayback = nil
    }
}

/// Full-screen playback that pages vertically between the post's videos,
/// TikTok/Reels style, with the post's own chrome layered over it.
struct PostVideoPager: View {
    let videos: [PostVideo]
    let startingAt: Int
    var context: PostVideoContext?
    /// The topic these videos belong to, so a recommendation never repeats it.
    var topicID: Int?
    var onLike: (() -> Void)?
    var onComment: (() -> Void)?
    var onVote: ((VoteDirection, String?) -> Void)?
    var onRepost: (() -> Void)?
    var onReport: (() -> Void)?
    /// Destinations opened over the video. Presented here rather than in the
    /// post behind, so dismissing one returns to the video.
    var node: SidebarNodeSummary?
    var author: UserProfileTarget?
    let onClose: () -> Void

    @State private var selection: Int
    /// The page the scroll view rests on; `selection` follows it.
    @State private var scrolledPage: Int?
    /// How far the first page is pulled down past the top, for pull to close.
    @State private var pullDown: CGFloat = 0
    /// Tapping the video hides every control, so nothing covers the frame.
    @State private var isChromeVisible = true
    @State private var transport = VideoTransportState()
    /// Mirrors the chrome's covered state, so a hidden clip stops playing.
    @State private var isCovered = false
    /// Videos from other topics, appended as the reader swipes up. Each brings
    /// its own post, so the chrome changes with the page.
    @State private var recommendations: [VideoFeedStore.Item] = []
    /// A top-up is in flight; keeps one swipe from starting several walks.
    @State private var isLoadingRecommendation = false
    /// Nodes resolved for recommended videos, so their chrome gets the real
    /// logo instead of an initial.
    @State private var recommendedNodes: [Int: SidebarNodeSummary] = [:]
    /// 举报 target, presented over the player rather than behind it — a sheet on
    /// this view stays inside the full-screen cover.
    @State private var flagTarget: FlagTarget?
    @Environment(VideoMuteState.self) private var mute
    @Environment(AppState.self) private var app

    init(
        videos: [PostVideo],
        startingAt: Int,
        context: PostVideoContext? = nil,
        topicID: Int? = nil,
        onLike: (() -> Void)? = nil,
        onComment: (() -> Void)? = nil,
        onVote: ((VoteDirection, String?) -> Void)? = nil,
        onRepost: (() -> Void)? = nil,
        onReport: (() -> Void)? = nil,
        node: SidebarNodeSummary? = nil,
        author: UserProfileTarget? = nil,
        onClose: @escaping () -> Void
    ) {
        self.videos = videos
        self.startingAt = startingAt
        self.context = context
        self.topicID = topicID
        self.onLike = onLike
        self.onComment = onComment
        self.onVote = onVote
        self.onRepost = onRepost
        self.onReport = onReport
        self.node = node
        self.author = author
        self.onClose = onClose
        _selection = State(initialValue: startingAt)
        _scrolledPage = State(initialValue: startingAt)
    }

    var body: some View {
        MediaViewerChrome(
            context: currentContext,
            // Only the post's own videos are a countable set; what comes after
            // is an open-ended feed, so the indicator stops there.
            pageIndicator: selection < videos.count && videos.count > 1
                ? "\(selection + 1)/\(videos.count)"
                : nil,
            node: currentNode,
            author: currentAuthor,
            onLike: currentOnLike,
            onComment: currentOnComment,
            onVote: currentOnVote,
            onRepost: currentOnRepost,
            onReport: currentOnReport,
            middleBar: AnyView(VideoTransportBar(transport: transport)),
            onClose: onClose,
            isVisible: $isChromeVisible,
            // A covered clip stops playing: the node and profile pages sit on
            // top of the video, and a hidden one should not keep talking.
            onCoveredChange: { isCovered = $0 }
        ) {
            pages
        }
        // Resetting the transport is the incoming *page's* job, not this one's:
        // both fire on a selection change with no defined order, and this one
        // landing second wiped the closures the new page had just published,
        // leaving play/pause and the scrubber inert.
        .onChange(of: selection) { _, _ in
            Task { await topUpRecommendations() }
        }
        .task {
            // One spare page from the start, so the very first upward swipe on
            // a single-video post has somewhere to go.
            await topUpRecommendations()
        }
        .sheet(item: $flagTarget) { target in
            FlagSheet(target: target)
        }
    }

    // MARK: Pages

    private var pageCount: Int { videos.count + recommendations.count }

    private func video(at index: Int) -> PostVideo? {
        if index < videos.count { return videos[index] }
        let offset = index - videos.count
        return recommendations.indices.contains(offset) ? recommendations[offset].video : nil
    }

    /// The topic a page's viewing is reported against: the host topic for the
    /// clip the pager opened on, a recommendation's own topic for the rest. The
    /// post's other videos are not any topic's clip as far as the server is
    /// concerned, so they report nothing.
    private func watchTopicID(at index: Int) -> Int? {
        if index == 0, !videos.isEmpty { return topicID }
        let offset = index - videos.count
        return recommendations.indices.contains(offset) ? recommendations[offset].post.id : nil
    }

    /// The recommendation showing, if the reader has swiped past the post's own
    /// videos.
    private var currentRecommendation: VideoFeedStore.Item? {
        let offset = selection - videos.count
        guard offset >= 0, recommendations.indices.contains(offset) else { return nil }
        return recommendations[offset]
    }

    // MARK: Chrome for whichever page is showing

    private var currentContext: PostVideoContext? {
        guard let item = currentRecommendation else { return context }
        return PostVideoPresentation(
            post: item.post,
            node: recommendedNodes[item.post.id]
        ).context(app: app)
    }

    private var currentNode: SidebarNodeSummary? {
        guard let item = currentRecommendation else { return node }
        return recommendedNodes[item.post.id]
    }

    private var currentAuthor: UserProfileTarget? {
        guard let item = currentRecommendation else { return author }
        return item.post.authorProfileTarget
    }

    private var currentOnLike: (() -> Void)? {
        guard let item = currentRecommendation else { return onLike }
        return {
            let wasLiked = app.isLiked(item.post)
            app.toggleLike(item.post)
            // The suggestion was resolved through its topic, so unlike a feed
            // row this one knows the first post's id and the like can be real.
            guard !wasLiked, let postID = item.post.opPostID else { return }
            Task { try? await DiscourseClient().likePost(id: postID) }
        }
    }

    private var currentOnComment: (() -> Void)? {
        guard let item = currentRecommendation else { return onComment }
        return {
            onClose()
            app.openTopicPage(id: item.post.id)
        }
    }

    /// A recommendation votes through `app` like a feed row does, so the vote
    /// survives the player closing and shows on the card if it's on screen.
    private var currentOnVote: ((VoteDirection, String?) -> Void)? {
        guard let item = currentRecommendation else { return onVote }
        return { direction, reaction in
            app.castVote(direction, on: item.post, reaction: reaction)
        }
    }

    private var currentOnRepost: (() -> Void)? {
        guard let item = currentRecommendation else { return onRepost }
        return {
            onClose()
            app.startRepost(of: item.post, url: item.post.topicURL)
        }
    }

    private var currentOnReport: (() -> Void)? {
        guard let item = currentRecommendation else {
            // The post these videos belong to. `onReport` from the presenter is
            // unused: the sheet has to be presented from inside the cover, or it
            // opens behind it.
            guard let topicID else { return onReport }
            return {
                flagTarget = FlagTarget(
                    kind: .topic,
                    id: topicID,
                    authorUsername: context?.authorUsername
                )
            }
        }
        return {
            flagTarget = FlagTarget(
                kind: .topic,
                id: item.post.id,
                authorUsername: item.post.authorUsername
            )
        }
    }

    /// Keeps `pagesAhead` unseen pages below the reader, which is what makes
    /// the upward swipe feel endless rather than loading on demand. Two, as
    /// short-video apps do: the next page is already built (its player
    /// buffering, its cover drawn) by the time the reader swipes to it, and
    /// the one after has its cover and stream looked up.
    private func topUpRecommendations() async {
        guard !isLoadingRecommendation else { return }
        isLoadingRecommendation = true
        defer { isLoadingRecommendation = false }

        while selection >= pageCount - Self.pagesAhead {
            var excluded = Set(recommendations.map(\.post.id))
            if let topicID { excluded.insert(topicID) }
            guard let item = await VideoFeedStore.shared.next(after: topicID, excluding: excluded) else { return }
            recommendations.append(item)
            if let node = await NodeCatalog.shared.node(slug: item.post.node) {
                recommendedNodes[item.post.id] = node
            }
        }
    }

    private static let pagesAhead = 2


    /// A vertical paging scroll view, one screen per page.
    ///
    /// This used to be a `.page` TabView rotated 90° (and each page rotated
    /// back), the old way to get vertical paging. Pages are appended to it as
    /// recommendations arrive, and an append landing while a swipe settled
    /// could leave it resting part-way between two pages, off centre with
    /// the next video showing, until something else made it lay out again.
    /// A scroll view with `.paging` has no such state to lose.
    ///
    /// Only the page on screen and its two neighbours are real pages, so the
    /// next clip is already prepared when the swipe lands and a long session
    /// doesn't hold a player per page; the rest are black stand-ins.
    private var pages: some View {
        ScrollView(.vertical) {
            VStack(spacing: 0) {
                ForEach(0..<pageCount, id: \.self) { index in
                    Group {
                        if abs(index - selection) <= 1, let video = video(at: index) {
                            FullScreenVideoPage(
                                video: video,
                                watchTopicID: watchTopicID(at: index),
                                isActive: selection == index && !isCovered,
                                isChromeVisible: $isChromeVisible,
                                transport: transport
                            )
                        } else {
                            Color.black
                        }
                    }
                    .containerRelativeFrame([.horizontal, .vertical])
                    // Nothing on a page may draw into its neighbours.
                    .clipped()
                    .id(index)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $scrolledPage)
        .scrollIndicators(.hidden)
        .ignoresSafeArea()
        .background(Color.black)
        .onChange(of: scrolledPage) { _, page in
            if let page, page != selection { selection = page }
        }
        // Pulling down on the first page closes the player: the overscroll
        // above it, measured while the finger is down.
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top
        } action: { _, offset in
            pullDown = max(0, -offset)
        }
        .onScrollPhaseChange { oldPhase, newPhase in
            guard oldPhase == .interacting, newPhase != .interacting else { return }
            if selection == 0, pullDown > 90 { onClose() }
        }
    }
}

/// The chrome shared by the full-screen video and image viewers: close / node /
/// overflow on top, author + title + actions on the bottom, tap to hide, and
/// the node and profile pages layered above.
///
/// Only the media itself differs between the two, so it comes in as content.
struct MediaViewerChrome<Content: View>: View {
    let context: PostVideoContext?
    /// "2/5" style position, when the viewer is paging.
    var pageIndicator: String?
    var node: SidebarNodeSummary?
    var author: UserProfileTarget?
    var onLike: (() -> Void)?
    var onComment: (() -> Void)?
    var onVote: ((VoteDirection, String?) -> Void)?
    var onRepost: (() -> Void)?
    /// Opens the native flag sheet for whatever is showing.
    var onReport: (() -> Void)?
    /// Sits between the caption and the action bar. The video puts its
    /// transport row here; the image viewer has nothing to put.
    var middleBar: AnyView?
    /// The image viewer dims this during its drag-to-dismiss; the media stays
    /// opaque while the room darkens/lightens around it.
    var backgroundOpacity: Double = 1
    let onClose: () -> Void
    @Binding var isVisible: Bool
    /// Reports when a node or profile page covers the media, so a video can
    /// pause behind it.
    var onCoveredChange: ((Bool) -> Void)?
    @ViewBuilder let content: Content

    @State private var isShowingNode = false
    @State private var isShowingAuthor = false
    @Environment(AppState.self) private var app

    /// True while a node or profile page is layered over the media.
    private var isCovered: Bool { isShowingNode || isShowingAuthor }

    var body: some View {
        ZStack {
            Color.black.opacity(backgroundOpacity).ignoresSafeArea()

            content

            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 0)
                bottomStack
            }
            .opacity(isVisible ? 1 : 0)
            // Hidden chrome must not keep intercepting taps meant for the media.
            .allowsHitTesting(isVisible)
        }
        .statusBarHidden()
        // Layered over the media, so closing either comes back here.
        .overlay {
            if isShowingNode, let node {
                NodeDetailOverlay(node: node) {
                    withAnimation(.overlayPush) {
                        isShowingNode = false
                    }
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
                // This chrome is itself inside a full-screen cover, so the node
                // page needs its own host or its links leave for Safari.
                .appPresentationHost(app: app)
            }
        }
        .overlay {
            if isShowingAuthor, let author {
                PublicProfileOverlay(target: author) {
                    withAnimation(.overlayPush) {
                        isShowingAuthor = false
                    }
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        // Opening a post from either page swaps `app.selectedPost`, which
        // renders in the layer *below* this cover — so the cover has to get out
        // of the way or the new post opens invisibly behind the media.
        .onChange(of: app.selectedPost.id) { _, _ in
            guard isCovered else { return }
            isShowingNode = false
            isShowingAuthor = false
            onClose()
        }
        .onChange(of: isCovered) { _, covered in onCoveredChange?(covered) }
    }

    /// Caption, then the media's own controls, then actions.
    private var bottomStack: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let context { caption(for: context) }

            if let middleBar { middleBar }

            if let context {
                PostVideoActionBar(
                    context: context,
                    onLike: onLike,
                    onComment: onComment,
                    onVote: onVote,
                    onRepost: onRepost
                )
            }
        }
        .padding(.horizontal, FloatingHeader.horizontalInset)
        .padding(.bottom, 30)
        .background {
            LinearGradient(
                colors: [.black.opacity(0), .black.opacity(0.65)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
        }
    }

    /// Avatar + username on one line, title beneath.
    private func caption(for context: PostVideoContext) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.overlayPush) {
                    isShowingAuthor = true
                }
            } label: {
                HStack(spacing: 8) {
                    RemoteAvatar(
                        url: context.authorAvatarURL,
                        letter: context.authorLetter,
                        size: 26
                    )
                    if let username = context.authorUsername {
                        Text("u/\(username)")
                            .font(Theme.body(13, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                // Only the avatar and name are tappable, not the trailing gap —
                // the title below is not a profile link.
                .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .disabled(author == nil)
            .accessibilityLabel("打开 \(context.authorUsername ?? "") 的主页")

            Text(context.title)
                .font(Theme.body(15, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Close, node identity, and the overflow menu. Sizing and glass treatment
    /// match the post reader's floating header so the two read as one system.
    private var topBar: some View {
        HStack(spacing: 12) {
            FloatingHeaderButton(action: onClose) {
                FloatingHeaderIcon(systemName: "xmark")
            }
            .accessibilityLabel("关闭")

            Spacer(minLength: 8)

            if let context {
                Button {
                    withAnimation(.overlayPush) {
                        isShowingNode = true
                    }
                } label: {
                    HStack(spacing: 7) {
                        RemoteAvatar(
                            url: context.nodeLogoURL,
                            letter: context.nodeLetter,
                            size: 22,
                            cornerRadius: 11
                        )
                        Text(context.nodeName)
                            .font(Theme.body(14, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .disabled(node == nil)
                .accessibilityLabel("打开节点 \(context.nodeName)")
            }

            Spacer(minLength: 8)

            if let pageIndicator {
                Text(pageIndicator)
                    .font(Theme.body(12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .monospacedDigit()
            }

            Menu {
                if let url = context?.shareURL {
                    ShareLink(item: url) { Label("分享", systemImage: "square.and.arrow.up") }
                    Button {
                        UIPasteboard.general.setItems([[
                            UTType.url.identifier: url,
                            UTType.utf8PlainText.identifier: url.absoluteString,
                        ]])
                        ToastCenter.shared.show(AppString("链接已复制"))
                    } label: {
                        Label("复制链接", systemImage: "link")
                    }
                }
                if let onReport {
                    Button(role: .destructive, action: onReport) {
                        Label("举报", systemImage: "flag")
                    }
                }
            } label: {
                FloatingHeaderIcon(systemName: "ellipsis")
            }
            .glassButton(tint: FloatingHeader.glassTint, shape: .circle)
            .shadow(color: FloatingHeader.shadow, radius: 9, y: 6)
            .accessibilityLabel("更多")
        }
        .padding(.horizontal, FloatingHeader.horizontalInset)
        .padding(.top, 8)
        .padding(.bottom, 14)
        // Keeps white text legible over bright media.
        .background {
            LinearGradient(
                colors: [.black.opacity(0.55), .black.opacity(0)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .top)
            .allowsHitTesting(false)
        }
    }
}

/// The player's own action row, laid out like the OP's in the post reader:
/// counted stats in filled capsules on the left, icon-only actions as circles on
/// the right, everything the same height.
///
/// Same shapes, different fill — `Theme.surface` disappears against video, so
/// the capsules and circles are white at low opacity instead. The upvote uses
/// Lucide's `arrow-big-up` like the reader's `VoteControl`, and it is a *like*
/// rather than a score: the chrome context carries `likeCount`/`isLiked`, not a
/// vote direction, and no surface here can downvote.
private struct PostVideoActionBar: View {
    let context: PostVideoContext
    var onLike: (() -> Void)?
    var onComment: (() -> Void)?
    /// discourse-vote. Absent (or a nil score) falls back to the like button.
    var onVote: ((VoteDirection, String?) -> Void)?
    /// Quotes this topic in the composer — the same 转发 the reader offers, not
    /// a share sheet.
    var onRepost: (() -> Void)?

    /// Matches `PostDetailOverlay.actionControlHeight`, so the two rows read as
    /// the same control set.
    private static let controlHeight: CGFloat = 40

    var body: some View {
        HStack(spacing: 10) {
            capsule {
                if let score = context.voteScore, let onVote {
                    // The reader's own control, so up *and* down are here and a
                    // long press still opens the face picker.
                    VoteControl(
                        score: score,
                        direction: context.voteDirection,
                        canVoteDown: context.canVoteDown,
                        onVote: onVote
                    )
                    // Tuned for light surfaces; over video the unvoted glyphs
                    // and the score need to be white.
                    .environment(\.voteControlTint, .white)
                } else {
                    Button {
                        onLike?()
                    } label: {
                        HStack(spacing: 4) {
                            Image(VoteControl.assetName(for: .up, filled: context.isLiked))
                                .renderingMode(.template)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 17, height: 17)
                                .foregroundStyle(context.isLiked ? Theme.accent : .white)
                            count(context.likeCount)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.pressable)
                    .accessibilityLabel(context.isLiked ? AppString("取消点赞") : AppString("点赞"))
                }
            }

            capsule {
                Button {
                    onComment?()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "bubble.left")
                            .font(.system(size: 15, weight: .medium))
                        count(context.commentCount)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .accessibilityLabel("评论")
            }

            Spacer(minLength: 8)

            if let onRepost {
                Button(action: onRepost) {
                    Image(systemName: "arrow.2.squarepath")
                        .font(.system(size: 15, weight: .medium))
                        .frame(width: Self.controlHeight, height: Self.controlHeight)
                        .background(.white.opacity(0.16), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.pressableIcon)
                .accessibilityLabel("转发")
            }
        }
        .font(Theme.body(12, weight: .medium))
        .foregroundStyle(.white)
    }

    /// The reader's counts never wrap; neither do these.
    private func count(_ value: Int) -> some View {
        Text(Self.compact(value))
            .font(Theme.body(12, weight: .semibold))
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
    }

    private func capsule<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 12) {
            content()
        }
        .padding(.horizontal, 12)
        .frame(height: Self.controlHeight)
        .background(.white.opacity(0.16), in: Capsule())
    }

    /// 18300 → "1.8万", matching the feed's counts.
    static func compact(_ value: Int) -> String {
        if value >= 10_000 {
            return String(format: AppString("%.1f万"), Double(value) / 10_000)
        }
        if value >= 1_000 {
            return String(format: "%.1fk", Double(value) / 1_000)
        }
        return "\(value)"
    }
}

/// One page of the full-screen pager. Only the active page plays, so scrolling
/// away stops the audio.
private struct FullScreenVideoPage: View {
    let video: PostVideo
    /// The topic this clip's viewing is reported against; nil reports nothing.
    let watchTopicID: Int?
    let isActive: Bool
    /// Owned by the pager so every control hides and shows together.
    @Binding var isChromeVisible: Bool
    /// Published to, not read from: the transport row is drawn by the pager so
    /// it can sit between the caption and the action buttons.
    let transport: VideoTransportState

    @State private var player: AVPlayer?
    @State private var timeObserver: Any?
    @State private var endObserver: NSObjectProtocol?
    /// Whether this page should be playing, as of *now*.
    ///
    /// `isActive` can't be read once the work goes async: preparing a player
    /// awaits the HLS lookup, and the view value that started that work is a
    /// snapshot — a page swiped to during the lookup still sees the `isActive`
    /// it had when it was a neighbour. That is why a recommendation swiped up
    /// to came out silent and frozen. `@State` is a reference to a box, so this
    /// reads the current answer whichever order the events arrive in; nil means
    /// nothing has decided yet.
    @State private var isPlaybackAllowed: Bool?
    @State private var bufferObservation: NSKeyValueObservation?
    @State private var isBuffering = false
    /// Whether the player layer has drawn the clip's first frame; until then
    /// the cover stands in for it.
    @State private var hasFirstFrame = false
    /// The transcoder's cover, for a clip whose HTML names none.
    @State private var fallbackPoster: URL?
    /// How long this page's clip has really run, and how much of that the
    /// server has been told.
    @State private var watch = VideoWatchMeter()
    @State private var reportedWatch: TimeInterval = 0
    @Environment(VideoMuteState.self) private var mute

    var body: some View {
        ZStack {
            Color.black

            // The clip's cover until its first frame is on screen, as
            // short-video apps do: a swipe lands on a picture, not on black.
            if !hasFirstFrame, let posterURL {
                CachedRemoteImage(url: posterURL, maxPointSize: VideoPoster.maxPointSize) { image in
                    image.resizable().scaledToFit()
                } placeholder: {
                    Color.black
                }
                // Not `ignoresSafeArea`: inside the rotated pager that grew
                // the cover past its page, into the reader's view of the
                // next page, and pushed the picture off centre.
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.opacity)
            }

            if let player {
                // Fills the page and lets `.resizeAspect` on the player layer
                // do the letterboxing. A SwiftUI `.aspectRatio(contentMode:
                // .fit)` here would collapse the view — a `UIViewRepresentable`
                // has no intrinsic size, so there is no ratio to fit — and the
                // bottom alignment then dropped the video into the lower half.
                InlineVideoSurface(player: player, gravity: .resizeAspect) { ready in
                    hasFirstFrame = ready
                }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()
            }

            // The wait here is the longest of the three surfaces: resolving the
            // stream, then buffering it, on a page that is otherwise black.
            if showsLoading {
                VideoLoadingIndicator(size: 26)
            }
        }
        // The cover's fade only: an animated transaction reaching the pager
        // while it settles could move its pages.
        .animation(.easeOut(duration: 0.15), value: hasFirstFrame)
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.quick) { isChromeVisible.toggle() }
        }
        .task { await prepare() }
        .onDisappear(perform: teardown)
        .onChange(of: isActive) { _, active in
            isPlaybackAllowed = active
            if active {
                // The player may still be resolving; `prepare` finishes the job
                // by reading `isPlaybackAllowed` when it has one.
                player?.play()
                takeOverTransport()
            } else {
                player?.pause()
                reportWatch()
            }
        }
        .onChange(of: mute.isMuted) { _, muted in player?.isMuted = muted }
    }

    /// Tells the server how much of this clip was played, when the reader
    /// swipes off it or closes the pager: what plays next leans on what gets
    /// watched through and away from what is swiped past at once. A page come
    /// back to keeps counting, and reports again only if more was played.
    private func reportWatch() {
        guard let watchTopicID, watch.played > reportedWatch else { return }
        reportedWatch = watch.played
        let played = watch.played
        let length = transportDuration
        Task { try? await DiscourseClient().reportVideoWatch(topicID: watchTopicID, watched: played, duration: length) }
    }

    /// The clip's length if the player has worked it out, else zero: the
    /// server knows the length of anything it transcoded.
    private var transportDuration: TimeInterval {
        let total = player?.currentItem?.duration.seconds ?? 0
        return total.isFinite && total > 0 ? total : 0
    }

    private func prepare() async {
        guard player == nil else { return }
        // Seeded before the await, so an `onChange` landing mid-lookup wins.
        if isPlaybackAllowed == nil { isPlaybackAllowed = isActive }
        // A post's video often has no cover in its HTML; the transcoder's
        // comes from the same lookup the stream needs, so it costs nothing.
        if video.posterSrc == nil, let upload = PostInlineRenderer.resolvedLink(video.src) {
            fallbackPoster = await AnyVideoResolver.shared.posterURL(forUpload: upload)
        }
        guard let url = await AnyVideoResolver.shared.playableURL(for: video) else { return }
        let player = AVPlayer(url: url)
        player.isMuted = mute.isMuted
        player.actionAtItemEnd = .none
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: player.currentItem,
            queue: .main
        ) { _ in
            Task { @MainActor in
                player.seek(to: .zero)
                // Only the page on screen loops. Restarting unconditionally
                // gave a swiped-away page a second life, audio and all.
                if isPlaybackAllowed == true { player.play() }
            }
        }

        bufferObservation = observeBuffering(player) { isBuffering = $0 }

        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.2, preferredTimescale: 600),
            queue: .main
        ) { time in
            Task { @MainActor in
                watch.tick(at: ProcessInfo.processInfo.systemUptime, playing: isPlaybackAllowed == true && player.timeControlStatus == .playing)
                // Only the visible page drives the shared transport row — and
                // read that from state, not from the `isActive` this closure
                // captured. A page prepared as a neighbour captured `false`, so
                // once swiped to it never reported a position and the scrub bar
                // stayed pinned at zero while the video played.
                guard isPlaybackAllowed == true, !transport.isScrubbing else { return }
                let total = player.currentItem?.duration.seconds ?? 0
                if total.isFinite, total > 0 {
                    transport.duration = total
                    transport.progress = min(max(time.seconds / total, 0), 1)
                }
            }
        }

        self.player = player
        // Decided from live state, not from the `isActive` this call started
        // with: by now the reader may well have swiped onto this page.
        if isPlaybackAllowed == true {
            player.play()
            takeOverTransport()
        }
    }

    /// Clears the shared transport row and rewires it to this page.
    ///
    /// One call, in one place, so the elapsed time, the scrub position and the
    /// play/pause button always describe the video on screen — and never a
    /// half-reset mixture of the old one and the new.
    private func takeOverTransport() {
        transport.reset()
        publishControls()
        transport.isPlaying = player?.timeControlStatus != .paused
    }

    /// Hands the pager's transport row a way to drive this page's player.
    private func publishControls() {
        transport.togglePlayback = {
            guard let player else { return }
            if player.timeControlStatus == .playing {
                player.pause()
                transport.isPlaying = false
            } else {
                player.play()
                transport.isPlaying = true
            }
        }
        transport.seek = { fraction in
            guard let player, transport.duration > 0 else { return }
            player.seek(to: CMTime(seconds: transport.duration * fraction, preferredTimescale: 600))
        }
    }

    /// Only the page being watched reports loading; neighbours are prepared
    /// ahead of time and are not waiting on anything the reader can see.
    private var showsLoading: Bool {
        guard isPlaybackAllowed == true else { return false }
        return player == nil || isBuffering
    }

    private var posterURL: URL? {
        video.posterSrc.flatMap { PostInlineRenderer.resolvedLink($0) } ?? fallbackPoster
    }

    private func teardown() {
        reportWatch()
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        bufferObservation?.invalidate()
        bufferObservation = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = nil
        player?.pause()
        player = nil
        // The surface goes with the player; the cover stands in again if the
        // page comes back.
        hasFirstFrame = false
    }
}

/// Play/pause, scrub track, elapsed time and mute. Driven by whichever page is
/// on screen through `VideoTransportState`.
private struct VideoTransportBar: View {
    let transport: VideoTransportState
    @Environment(VideoMuteState.self) private var mute

    var body: some View {
        HStack(spacing: 12) {
            Button { transport.togglePlayback?() } label: {
                Image(systemName: transport.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(transport.isPlaying ? AppString("暂停") : AppString("播放"))

            GeometryReader { proxy in
                // A thin track with the knob riding on it. Track and fill
                // used to be as tall as the knob, so the knob merged into
                // the fill's rounded end and made an odd blob near the start.
                let knob: CGFloat = 11
                let played = proxy.size.width * transport.progress
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.25))
                        .frame(height: 3)
                    Capsule()
                        .fill(.white)
                        .frame(width: played, height: 3)
                    Circle()
                        .fill(.white)
                        .frame(width: knob, height: knob)
                        // Kept inside the track at both ends.
                        .offset(x: min(max(played - knob / 2, 0), max(proxy.size.width - knob, 0)))
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle().inset(by: -12))
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            transport.isScrubbing = true
                            transport.progress = min(max(value.location.x / proxy.size.width, 0), 1)
                        }
                        .onEnded { _ in
                            transport.seek?(transport.progress)
                            transport.isScrubbing = false
                        }
                )
            }
            .frame(height: 11)

            Text(Self.timestamp(transport.progress * transport.duration))
                .font(Theme.body(11, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
                .monospacedDigit()

            Button {
                mute.isMuted.toggle()
            } label: {
                Image(systemName: mute.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(mute.isMuted ? AppString("取消静音") : AppString("静音"))
        }
    }

    private static func timestamp(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "00:00" }
        let total = Int(seconds)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

/// Paged full-screen viewer with pinch-zoom.
///
/// `selection` is a binding rather than `@State`: `@State` only reads its
/// initial value once, so opening the viewer on a different image while it is
/// already presented would keep showing the first one.
struct PostImageViewer: View {
    let images: [PostImage]
    @Binding var selection: Int
    /// Same post identity the video viewer shows. Optional so the post detail's
    /// inline images can still open without it.
    var context: PostVideoContext?
    /// The topic these images belong to, for 举报 and 转发. Same reason the video
    /// pager needs it: the context alone carries no id.
    var topicID: Int?
    var node: SidebarNodeSummary?
    var author: UserProfileTarget?
    var onLike: (() -> Void)?
    var onComment: (() -> Void)?
    var onVote: ((VoteDirection, String?) -> Void)?
    var onRepost: (() -> Void)?

    let onClose: () -> Void

    @State private var isChromeVisible = true
    /// 举报, presented from inside the viewer — a sheet put on the presenter
    /// would open behind this cover.
    @State private var flagTarget: FlagTarget?
    /// Drag-to-dismiss: how far the image has been pulled down.
    @State private var dragOffset: CGFloat = 0
    /// nil until this gesture's direction is decided; false = it's a page
    /// swipe or upward drag, leave it to the TabView.
    @State private var isDismissDrag: Bool?
    /// Zoomed images pan with the drag instead of dismissing.
    @State private var isZoomed = false

    var body: some View {
        MediaViewerChrome(
            context: context,
            pageIndicator: images.count > 1 ? "\(selection + 1)/\(images.count)" : nil,
            node: node,
            author: author,
            onLike: onLike,
            onComment: onComment,
            onVote: onVote,
            onRepost: onRepost,
            onReport: topicID.map { id in
                {
                    flagTarget = FlagTarget(
                        kind: .topic,
                        id: id,
                        authorUsername: context?.authorUsername
                    )
                }
            },
            backgroundOpacity: 1 - Double(min(max(dragOffset, 0) / 500, 0.8)),
            onClose: onClose,
            isVisible: $isChromeVisible
        ) {
            TabView(selection: $selection) {
                ForEach(Array(images.enumerated()), id: \.offset) { index, image in
                    ZoomableImage(
                        urlString: image.fullSizeURLString,
                        aspectRatio: image.aspectRatio,
                        onToggleChrome: {
                            withAnimation(.quick) { isChromeVisible.toggle() }
                        },
                        onZoomChanged: { isZoomed = $0 }
                    )
                    .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            // Telegram-style: the image follows the finger down and shrinks a
            // little while the room dims out behind it.
            .offset(y: dragOffset)
            .scaleEffect(max(1 - dragOffset / 1400, 0.85))
            .simultaneousGesture(dismissDragGesture, isEnabled: !isZoomed)
        }
        .sheet(item: $flagTarget) { target in
            FlagSheet(target: target)
        }
    }

    /// Vertical pull dismisses; horizontal swipes stay with the pager. The
    /// direction is decided once per gesture from its first movement.
    private var dismissDragGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                if isDismissDrag == nil {
                    let translation = value.translation
                    isDismissDrag = translation.height > 0
                        && abs(translation.height) > abs(translation.width) * 1.2
                    if isDismissDrag == true {
                        withAnimation(.quick) { isChromeVisible = false }
                    }
                }
                guard isDismissDrag == true else { return }
                dragOffset = max(0, value.translation.height)
            }
            .onEnded { value in
                let wasDismissDrag = isDismissDrag == true
                isDismissDrag = nil
                guard wasDismissDrag else { return }
                if dragOffset > 130 || value.velocity.height > 900 {
                    onClose()
                } else {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                        dragOffset = 0
                    }
                    withAnimation(.quick) { isChromeVisible = true }
                }
            }
    }
}

/// Pinch to zoom, drag to pan while zoomed, double-tap to toggle — around
/// whatever content is handed to it.
///
/// Backed by a real `UIScrollView` rather than SwiftUI gestures: a SwiftUI
/// `DragGesture` inside the paged `TabView` kept getting cancelled by the
/// pager's own pan, so a zoomed image only moved a little per drag and then
/// jumped back. A zooming scroll view tracks the finger 1:1, has momentum and
/// rubber-banding, and hands the swipe over to the pager once it reaches an
/// edge, the way Photos does.
///
/// Split out from `ZoomableImage` so the chat's own image preview, which loads
/// its picture itself (it also has to share and save it), can zoom without
/// downloading it a second time through a URL-driven view.
struct ZoomableContainer<Content: View>: View {
    var onToggleChrome: (() -> Void)?
    /// Reports zoomed-in state so a viewer can disable drag-to-dismiss while
    /// the drag should pan the magnified image instead.
    var onZoomChanged: ((Bool) -> Void)?
    /// Must size itself to the *content* — an `Image` with `.scaledToFit()`
    /// does, and that fitted frame is what the pan limits are measured from.
    @ViewBuilder let content: Content

    /// The content's fitted size at 1×, so panning stops at the picture's
    /// edges instead of the letterbox around it.
    @State private var contentSize: CGSize = .zero

    var body: some View {
        ZoomingScrollView(
            fittedSize: contentSize,
            maxScale: 6,
            onToggleChrome: onToggleChrome,
            onZoomChanged: onZoomChanged,
            content: content
                .onGeometryChange(for: CGSize.self) { $0.size } action: { contentSize = $0 }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        )
    }
}

private struct ZoomingScrollView<Content: View>: UIViewRepresentable {
    var fittedSize: CGSize
    var maxScale: CGFloat
    var onToggleChrome: (() -> Void)?
    var onZoomChanged: ((Bool) -> Void)?
    let content: Content

    func makeCoordinator() -> Coordinator {
        Coordinator(hosting: UIHostingController(rootView: content))
    }

    func makeUIView(context: Context) -> ZoomScrollView {
        let scrollView = ZoomScrollView()
        scrollView.delegate = context.coordinator
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = maxScale
        scrollView.bouncesZoom = true
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.decelerationRate = .fast
        scrollView.backgroundColor = .clear

        let hosting = context.coordinator.hosting
        hosting.safeAreaRegions = []
        hosting.view.backgroundColor = .clear
        scrollView.addSubview(hosting.view)
        scrollView.zoomView = hosting.view

        let doubleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleDoubleTap(_:))
        )
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        // Single tap hides the chrome, matching the video viewer. Waits for
        // the double tap to fail so it doesn't swallow it.
        let singleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleSingleTap(_:))
        )
        singleTap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(singleTap)

        context.coordinator.parent = self
        return scrollView
    }

    func updateUIView(_ scrollView: ZoomScrollView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.hosting.rootView = content
        scrollView.maximumZoomScale = maxScale
        scrollView.fittedSize = fittedSize
    }

    @MainActor
    final class Coordinator: NSObject, UIScrollViewDelegate {
        let hosting: UIHostingController<Content>
        var parent: ZoomingScrollView?
        private var lastReportedZoomed = false

        init(hosting: UIHostingController<Content>) {
            self.hosting = hosting
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            (scrollView as? ZoomScrollView)?.zoomView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            (scrollView as? ZoomScrollView)?.updateInsets()
            report(scrollView.zoomScale)
        }

        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            report(scale)
        }

        private func report(_ scale: CGFloat) {
            let zoomed = scale > 1.01
            guard zoomed != lastReportedZoomed else { return }
            lastReportedZoomed = zoomed
            parent?.onZoomChanged?(zoomed)
        }

        @objc func handleSingleTap(_ recognizer: UITapGestureRecognizer) {
            parent?.onToggleChrome?()
        }

        @objc func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard let scrollView = recognizer.view as? ZoomScrollView,
                  let zoomView = scrollView.zoomView else { return }
            if scrollView.zoomScale > scrollView.minimumZoomScale + 0.01 {
                scrollView.setZoomScale(scrollView.minimumZoomScale, animated: true)
            } else {
                // Zoom in on the tapped spot, not the centre.
                let target: CGFloat = min(2.5, scrollView.maximumZoomScale)
                let point = recognizer.location(in: zoomView)
                let size = CGSize(
                    width: scrollView.bounds.width / target,
                    height: scrollView.bounds.height / target
                )
                scrollView.zoom(
                    to: CGRect(
                        x: point.x - size.width / 2,
                        y: point.y - size.height / 2,
                        width: size.width,
                        height: size.height
                    ),
                    animated: true
                )
            }
        }
    }
}

/// The zoom view always fills the scroll view at 1×; negative content insets
/// then trim the letterbox off the scrollable area, so a pan ends at the
/// picture's edges and an axis smaller than the screen stays centred.
private final class ZoomScrollView: UIScrollView {
    weak var zoomView: UIView?
    var fittedSize: CGSize = .zero {
        didSet {
            if oldValue != fittedSize { updateInsets() }
        }
    }
    private var laidOutSize: CGSize = .zero

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let zoomView, bounds.size != laidOutSize, bounds.size != .zero else { return }
        // First layout or rotation: start over at 1× in the new size.
        laidOutSize = bounds.size
        zoomScale = 1
        zoomView.frame = CGRect(origin: .zero, size: bounds.size)
        contentSize = bounds.size
        updateInsets()
    }

    func updateInsets() {
        let scale = zoomScale
        let container = bounds.size
        guard container != .zero else { return }
        let fitted = fittedSize == .zero ? container : CGSize(
            width: min(fittedSize.width, container.width),
            height: min(fittedSize.height, container.height)
        )
        let horizontal = -(scale * container.width - max(scale * fitted.width, container.width)) / 2
        let vertical = -(scale * container.height - max(scale * fitted.height, container.height)) / 2
        let insets = UIEdgeInsets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
        if contentInset != insets { contentInset = insets }
    }
}

/// A remote image in a `ZoomableContainer`.
private struct ZoomableImage: View {
    let urlString: String
    /// From the post's HTML. A web view has no size of its own, and the
    /// container measures its pan limits from the content's fitted frame.
    var aspectRatio: CGFloat?
    var onToggleChrome: (() -> Void)?
    var onZoomChanged: ((Bool) -> Void)?

    private var url: URL? { PostInlineRenderer.resolvedLink(urlString) }

    var body: some View {
        ZoomableContainer(onToggleChrome: onToggleChrome, onZoomChanged: onZoomChanged) {
            if let url, url.isSVG {
                RemoteSVGImage(url: url) {
                    ProgressView().tint(.white)
                }
                .aspectRatio(aspectRatio ?? 1, contentMode: .fit)
            } else {
                raster
            }
        }
    }

    private var raster: some View {
        // Full resolution: this zooms to 6x, so a screen-sized decode would
        // go soft the moment it is magnified.
        CachedRemoteImage(
            url: url,
            maxPointSize: CachedRemoteImage<EmptyView, EmptyView>.fullResolution
        ) { image in
            image
                .resizable()
                .scaledToFit()
        } placeholder: {
            ProgressView().tint(.white)
        }
    }
}

// MARK: - Code

struct PostCodeBlockView: View {
    let language: String?
    let code: String
    @Environment(\.postTextSelectable) private var selectable

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let language, !language.isEmpty {
                Text(language)
                    .font(Theme.body(10, weight: .semibold))
                    .foregroundStyle(Theme.textMuted)
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
            }
            // Horizontal scroll rather than wrapping: wrapped code is unreadable.
            // The ScrollView must be clamped, or its content's intrinsic width
            // leaks out and widens the post instead of scrolling.
            ScrollView(.horizontal) {
                if selectable {
                    SelectableCodeText(code: code)
                        .padding(12)
                } else {
                    Text(code)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(Theme.text.opacity(0.9))
                        .textSelection(.enabled)
                        .padding(12)
                }
            }
            .scrollIndicators(.hidden)
            .clampedToWidth()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.cornerMedium, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.cornerMedium, style: .continuous)
                .strokeBorder(Theme.divider, lineWidth: 1)
        }
    }
}

// MARK: - Quotes

struct PostQuoteView: View {
    let quote: PostQuote
    let metrics: PostTextMetrics
    var onImageTap: ((PostImage) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if quote.username != nil || quote.topicTitle != nil {
                HStack(spacing: 7) {
                    if let avatar = quote.avatarURL {
                        CachedRemoteImage(url: PostInlineRenderer.resolvedLink(avatar)) { image in
                            image.resizable().scaledToFill()
                        } placeholder: {
                            Circle().fill(Theme.hover)
                        }
                        .frame(width: 18, height: 18)
                        .clipShape(Circle())
                    }
                    if let username = quote.username {
                        Text(username)
                            .font(Theme.body(12, weight: .semibold))
                            .foregroundStyle(Theme.text.opacity(0.75))
                    }
                    if let title = quote.topicTitle {
                        Text(title)
                            .font(Theme.body(12))
                            .foregroundStyle(Theme.textMuted)
                            .lineLimit(1)
                    }
                }
            }

            ForEach(quote.blocks) { block in
                PostBlockView(block: block, metrics: metrics.nested(), onImageTap: onImageTap)
            }
        }
        .padding(.leading, 12)
        .padding(.vertical, 2)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(Theme.accent.opacity(0.45))
                .frame(width: 3)
                .clipShape(Capsule())
        }
    }
}

struct PostBlockquoteView: View {
    let blocks: [PostBlock]
    let metrics: PostTextMetrics
    var onImageTap: ((PostImage) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(blocks) { block in
                PostBlockView(block: block, metrics: metrics.nested(), onImageTap: onImageTap)
            }
        }
        .padding(.leading, 12)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(Theme.divider)
                .frame(width: 3)
                .clipShape(Capsule())
        }
    }
}

// MARK: - Lists

struct PostListView: View {
    let ordered: Bool
    let items: [[PostBlock]]
    /// The number the first item shows — `<ol start>`.
    var start: Int = 1
    let metrics: PostTextMetrics
    var onImageTap: ((PostImage) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, blocks in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(ordered ? "\(start + index)." : "•")
                        .font(Theme.body(metrics.bodySize, weight: ordered ? .medium : .bold))
                        .foregroundStyle(Theme.textMuted)
                        .frame(minWidth: ordered ? 18 : 10, alignment: .trailing)

                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(blocks) { block in
                            PostBlockView(block: block, metrics: metrics, onImageTap: onImageTap)
                        }
                    }
                    // Item content wraps to the width left after the bullet.
                    .clampedToWidth()
                }
            }
        }
        .clampedToWidth()
    }
}

// MARK: - Table

struct PostTableView: View {
    let headers: [[PostInline]]
    let rows: [[[PostInline]]]
    let metrics: PostTextMetrics

    @Environment(EmojiImageStore.self) private var emoji

    var body: some View {
        ScrollView(.horizontal) {
            VStack(alignment: .leading, spacing: 0) {
                if !headers.isEmpty {
                    row(headers, isHeader: true)
                    Divider().overlay(Theme.divider)
                }
                ForEach(Array(rows.enumerated()), id: \.offset) { index, cells in
                    row(cells, isHeader: false)
                    if index < rows.count - 1 {
                        Divider().overlay(Theme.divider.opacity(0.6))
                    }
                }
            }
            .padding(10)
        }
        .scrollIndicators(.hidden)
        // Without this the table scrolls *and* widens the post.
        .clampedToWidth()
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.cornerMedium, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.cornerMedium, style: .continuous)
                .strokeBorder(Theme.divider, lineWidth: 1)
        }
    }

    private func row(_ cells: [[PostInline]], isHeader: Bool) -> some View {
        HStack(alignment: .top, spacing: 14) {
            ForEach(Array(cells.enumerated()), id: \.offset) { _, cell in
                PostInlineRenderer.text(for: cell, metrics: metrics, emoji: emoji)
                    .font(Theme.body(metrics.bodySize - 2, weight: isHeader ? .semibold : .regular))
                    .foregroundStyle(Theme.text.opacity(isHeader ? 0.95 : 0.82))
                    // Cells can hold long URLs; cap them so one cell can't make
                    // the table absurdly wide even though it scrolls.
                    .frame(minWidth: 64, maxWidth: 260, alignment: .leading)
            }
        }
        .padding(.vertical, 6)
    }
}

// MARK: - Details / spoiler

struct PostDetailsView: View {
    let summary: [PostInline]
    let blocks: [PostBlock]
    let metrics: PostTextMetrics
    var onImageTap: ((PostImage) -> Void)?

    @State private var isExpanded = false
    @Environment(EmojiImageStore.self) private var emoji

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.quicker) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .bold))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    PostInlineRenderer.text(for: summary, metrics: metrics, emoji: emoji)
                        .font(Theme.body(metrics.bodySize - 1, weight: .semibold))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(Theme.text.opacity(0.8))
            }
            .buttonStyle(.pressable)

            if isExpanded {
                ForEach(blocks) { block in
                    PostBlockView(block: block, metrics: metrics, onImageTap: onImageTap)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface.opacity(0.7), in: RoundedRectangle(cornerRadius: Theme.cornerMedium, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.cornerMedium, style: .continuous)
                .strokeBorder(Theme.divider, lineWidth: 1)
        }
    }
}

struct PostSpoilerView: View {
    let blocks: [PostBlock]
    let metrics: PostTextMetrics
    var onImageTap: ((PostImage) -> Void)?

    @State private var isRevealed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(blocks) { block in
                PostBlockView(block: block, metrics: metrics, onImageTap: onImageTap)
            }
        }
        .padding(8)
        // Fill the row so the scrim covers the content rather than sitting
        // beside it.
        .frame(maxWidth: .infinity, alignment: .leading)
        // Blur stays constant and the *overlay* fades. Animating blur radius
        // itself flickers on iOS (the reveal snaps back mid-animation).
        .blur(radius: isRevealed ? 0 : 11)
        .clipShape(RoundedRectangle(cornerRadius: Theme.cornerSmall, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.cornerSmall, style: .continuous)
                .fill(Theme.hover)
                .opacity(isRevealed ? 0 : 0.92)
                .overlay {
                    if !isRevealed {
                        Label("点击查看", systemImage: "eye.slash")
                            .font(Theme.body(12, weight: .semibold))
                            .foregroundStyle(Theme.textMuted)
                    }
                }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.22)) { isRevealed.toggle() }
        }
        .accessibilityLabel(isRevealed ? AppString("剧透内容已显示") : AppString("剧透内容，点击查看"))
    }
}

// MARK: - Onebox

struct PostOneboxView: View {
    let onebox: PostOnebox
    @Environment(\.openURL) private var openURL

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if let imageURL = onebox.imageURL {
                CachedRemoteImage(url: PostInlineRenderer.resolvedLink(imageURL)) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Theme.hover
                }
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: Theme.cornerSmall, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 4) {
                if let title = onebox.title {
                    // `lineLimit` alone doesn't help: an unbreakable title still
                    // reports a wide minimum width.
                    Text(title.breakingLongTokens())
                        .font(Theme.body(14, weight: .semibold))
                        .foregroundStyle(Theme.text)
                        .lineLimit(2)
                }
                if let description = onebox.descriptionText {
                    Text(description.breakingLongTokens())
                        .font(Theme.body(12))
                        .foregroundStyle(Theme.textMuted)
                        .lineLimit(2)
                }
                if let host = onebox.url.flatMap({ PostInlineRenderer.resolvedLink($0)?.host }) {
                    HStack(spacing: 4) {
                        if let favicon = onebox.faviconURL {
                            CachedRemoteImage(url: PostInlineRenderer.resolvedLink(favicon)) { image in
                                image.resizable().scaledToFit()
                            } placeholder: {
                                EmptyView()
                            }
                            .frame(width: 12, height: 12)
                        }
                        Text(host)
                            .font(Theme.body(11))
                            .foregroundStyle(Theme.textFaint)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }

            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface.opacity(0.7), in: RoundedRectangle(cornerRadius: Theme.cornerMedium, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.cornerMedium, style: .continuous)
                .strokeBorder(Theme.divider, lineWidth: 1)
        }
        .contentShape(RoundedRectangle(cornerRadius: Theme.cornerMedium, style: .continuous))
        .onTapGesture {
            if let url = onebox.url.flatMap({ PostInlineRenderer.resolvedLink($0) }) {
                openURL(url)
            }
        }
    }
}

// MARK: - Previews

#Preview("Full screen image chrome") {
    PostImageViewer(
        images: [PostImage(src: "https://www.nodeloc.com/uploads/default/original/3X/0/d/preview.jpeg",
                           href: nil, alt: nil, width: 900, height: 1200)],
        selection: .constant(0),
        context: PostVideoContext(
            nodeName: "n/MemeVideos",
            nodeLogoURL: nil,
            nodeColorHex: "E45735",
            title: AppString("哥们找到了作弊码"),
            authorUsername: "Spiritual-Pudding-70",
            authorAvatarURL: nil,
            likeCount: 18300,
            isLiked: false,
            commentCount: 569,
            shareURL: URL(string: "https://www.nodeloc.com/t/topic/86774"),
            voteScore: 128,
            voteDirection: .up,
            canVoteDown: true
        ),
        topicID: 86774,
        node: nil,
        author: UserProfileTarget(username: "Spiritual-Pudding-70"),
        onLike: {},
        onComment: {},
        onVote: { _, _ in },
        onRepost: {},
        onClose: {}
    )
    .environment(VideoMuteState.shared)
    .environment(AppState())
}

#Preview("Full screen video chrome") {
    PostVideoPager(
        videos: [
            PostVideo(src: "https://www.nodeloc.com/uploads/default/original/3X/0/d/" +
                           "0123456789abcdef0123456789abcdef01234567.mp4")
        ],
        startingAt: 0,
        context: PostVideoContext(
            nodeName: "n/MemeVideos",
            nodeLogoURL: nil,
            nodeColorHex: "E45735",
            title: AppString("哥们找到了作弊码"),
            authorUsername: "Spiritual-Pudding-70",
            authorAvatarURL: nil,
            likeCount: 18300,
            isLiked: false,
            commentCount: 569,
            shareURL: URL(string: "https://www.nodeloc.com/t/topic/86774"),
            voteScore: 128,
            voteDirection: .none,
            canVoteDown: true
        ),
        onLike: {},
        onComment: {},
        onVote: { _, _ in },
        onRepost: {},
        onReport: {},
        node: SidebarNodeSummary(
            id: 1, name: "MemeVideos", slug: "memevideos", description: "",
            memberCount: "1k", colorHex: "E45735", logoURL: nil,
            isCreator: false, isJoined: false, url: "/n/memevideos"
        ),
        author: UserProfileTarget(username: "Spiritual-Pudding-70"),
        onClose: {}
    )
    .environment(VideoMuteState.shared)
    .environment(AppState())
}
