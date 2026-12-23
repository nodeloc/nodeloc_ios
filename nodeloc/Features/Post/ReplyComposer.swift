//
//  ReplyComposer.swift
//  nodeloc
//
//  The "加入对话" reply bar at the bottom of a post. A simplified WYSIWYG
//  composer: rich text (real bold/italic/strike, not markdown tokens) exported
//  to markdown on submit, one image upload and one video upload. Images ride
//  as attachment chips since SwiftUI's rich editor can't inline them; a video
//  shows as a tile and goes into the reply as `[video id=…]`, like the web
//  editor writes it. (The GIF picker's
//  button is gone; its code stays unreachable for now.)
//

import PhotosUI
import SwiftUI

// MARK: - Emphasis attribute

/// A bitmask (bold=1, italic=2, strike=4) stored alongside the rendered font so
/// the exact styling can be recovered when exporting to markdown.
enum EmphasisAttribute: CodableAttributedStringKey {
    typealias Value = Int
    static let name = "nodeloc.emphasis"
}

extension AttributeScopes {
    struct NodelocAttributes: AttributeScope {
        let emphasis: EmphasisAttribute
    }
    var nodeloc: NodelocAttributes.Type { NodelocAttributes.self }
}

extension AttributeDynamicLookup {
    subscript<T: AttributedStringKey>(
        dynamicMember keyPath: KeyPath<AttributeScopes.NodelocAttributes, T>
    ) -> T {
        self[T.self]
    }
}

private enum Emphasis {
    static let bold = 1
    static let italic = 2
    static let strike = 4
}

/// Carries the reply text's natural height up so the editor can auto-grow.
private struct EditorHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct ReplyComposer: View {
    /// The exported markdown, owned by the parent (used for submit + clear).
    @Binding var text: String
    let isSubmitting: Bool
    let isAuthenticated: Bool
    /// A guest tapping the bar: the shared login prompt (`LoginPromptSheet`).
    var onRequestLogin: (() -> Void)? = nil
    /// Replying isn't open to this reader (the node wants members, say): what
    /// the folded bar says instead, and what tapping it does.
    var blockedText: String? = nil
    var onBlocked: (() -> Void)? = nil
    /// The username being replied to; shows a "回复xxx" header when set.
    var replyingTo: String? = nil
    /// Called when the user dismisses the reply target chip.
    var onClearReplyTarget: (() -> Void)? = nil
    let onSubmit: () -> Void
    /// Opens straight into the editor — when it replaces another bar (the
    /// lottery's) at the reader's request.
    var expandsOnAppear = false
    /// Bumped by every 加入讨论 entry outside the bar (an empty reply list,
    /// the red envelope's 回帖后领取…): opens the panel, focused.
    var focusRequest = 0
    /// Bumped by a tap on the dimmed page behind: folds the panel.
    var collapseRequest = 0
    /// Told when the panel opens or folds, so the page behind can dim.
    var onExpandedChange: ((Bool) -> Void)? = nil
    /// Told when the editor folds back into the bar.
    var onCollapse: (() -> Void)? = nil

    // Rich text is the source of truth while composing.
    @State private var rich = AttributedString()
    /// The selection, as character offsets into `rich`.
    @State private var selection: Range<Int> = 0..<0
    /// The editor's caret styling, and a way to insert into it.
    @State private var editorProxy = ComposerEditorProxy()
    /// `@user` / `#node` completion for this field.
    @State private var mentions = MentionAutocompleteStore()
    /// Editable images (tap to open the editor), like the topic composer.
    @State private var imageAttachments: [ComposeImageAttachment] = []
    @State private var editingImageID: UUID?
    /// Non-editable GIFs from Klipy.
    @State private var gifAttachments: [GifAttachment] = []

    @State private var focused = false
    @State private var mode: Mode = .plain
    @State private var showGiphy = false
    /// The emoji panel in the keyboard's place.
    @State private var showsEmojiPanel = false
    @State private var expanded = false

    // Height / drag.
    @State private var tall = false
    @State private var isDragging = false
    @State private var previewHeight: CGFloat = 0
    /// The height the drag started from, captured once.
    ///
    /// Recomputing it per frame is what made the sheet shake: `naturalHeight` is
    /// measured by a `GeometryReader` *inside* the editor, whose frame the drag
    /// is driving — so each new height changed the measurement, which changed
    /// the anchor, which moved the height again.
    @State private var dragBaseHeight: CGFloat = 0
    @State private var naturalHeight: CGFloat = 44
    private let minHeight: CGFloat = 44
    private let maxHeight: CGFloat = 320
    private let collapseThreshold: CGFloat = 60

    // Media state.
    @State private var pickerItem: PhotosPickerItem?
    @State private var isUploadingImage = false
    /// One video per reply, from Photos or Files (`ComposeVideoSource`).
    @State private var videoAttachment: ComposeVideoAttachment?
    @State private var videoPickerItem: PhotosPickerItem?
    @State private var isImportingVideoFile = false
    @State private var isPreparingVideo = false
    /// Why a picked video wasn't taken (too large, a format the server refuses).
    @State private var videoNotice: String?
    @State private var gifQuery = ""
    @State private var gifs: [GifItem] = []
    @State private var isSearchingGifs = false
    @State private var gifSearchTask: Task<Void, Never>?

    private enum Mode { case plain, formatting }

    private var plainText: String { String(rich.characters) }

    /// The caret as a character offset into `plainText`.
    private var caretOffset: Int? { selection.upperBound }

    /// Puts the caret at a character offset.
    private func setCaret(to offset: Int) {
        let caret = min(max(offset, 0), rich.characters.count)
        selection = caret..<caret
    }

    private func refreshMentions() {
        guard isAuthenticated, let caretOffset else {
            mentions.clear()
            return
        }
        mentions.update(text: plainText, caretOffset: caretOffset)
    }

    /// Replaces the token with the chosen name and puts the caret after it.
    /// Spliced into the attributed draft, so formatting elsewhere survives.
    private func pick(_ suggestion: MentionSuggestion) {
        guard let insertion = mentions.insertion(for: suggestion, in: plainText) else { return }
        let characters = rich.characters
        let lower = characters.index(characters.startIndex, offsetBy: insertion.range.lowerBound)
        let upper = characters.index(characters.startIndex, offsetBy: insertion.range.upperBound)
        rich.replaceSubrange(lower..<upper, with: AttributedString(insertion.replacement))
        text = ComposerEmojiCodec.plain(rich)
        setCaret(to: insertion.caretOffset)
    }

    /// Swaps the keyboard for the emoji panel, or back. Focus stays, so the
    /// caret does too; from the collapsed bar it opens straight on the panel.
    private func toggleEmojiPanel() {
        showGiphy = false
        if !expanded { withAnimation(.quicker) { expanded = true } }
        showsEmojiPanel.toggle()
        focused = true
    }

    private var hasImage: Bool { !imageAttachments.isEmpty }
    private var hasAttachments: Bool {
        !imageAttachments.isEmpty || !gifAttachments.isEmpty || videoAttachment?.upload.composerURLString != nil
    }
    private var hasVideo: Bool { videoAttachment != nil || isPreparingVideo }
    /// Sending before the video is up would post the reply without it.
    private var isVideoBusy: Bool {
        if isPreparingVideo { return true }
        switch videoAttachment?.upload {
        case .pending, .uploading: return true
        default: return false
        }
    }

    private var currentHeight: CGFloat {
        isDragging ? previewHeight : restingHeight
    }

    /// Where the editor sits when nothing is being dragged: the text's own
    /// height, or the full sheet once expanded.
    private var restingHeight: CGFloat {
        tall ? maxHeight : min(max(minHeight, naturalHeight), maxHeight)
    }

    private var canSubmit: Bool {
        isAuthenticated && !isSubmitting && !isVideoBusy
            && (!plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasAttachments)
    }

    var body: some View {
        Group {
            if expanded {
                // Opaque: it's a full editor with a toolbar under it.
                expandedComposer
                    .background(
                        Theme.bg,
                        in: UnevenRoundedRectangle(topLeadingRadius: 22, bottomLeadingRadius: 0, bottomTrailingRadius: 0, topTrailingRadius: 22, style: .continuous)
                    )
                    .background(alignment: .bottom) {
                        // Down through the home-indicator strip, so the page
                        // doesn't show under the panel.
                        Theme.bg.frame(height: 80).offset(y: 70)
                    }
                    .shadow(color: .black.opacity(0.12), radius: 16, x: 0, y: -4)
            } else {
                // Deliberately no background — the capsule floats, and an
                // opaque strip behind it would undo that.
                collapsedBar
            }
        }
        .onChange(of: expanded) { _, isExpanded in
            // Opened by the bar's emoji button too: the editor focuses either
            // way, and the panel flag decides what comes up under it.
            // Once the editor exists: set in the same turn that inserts it,
            // the focus has nothing to land on and the keyboard never comes
            // up — and setting it to the value it already has is no change.
            focused = false
            if isExpanded {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { focused = true }
            }
            onExpandedChange?(isExpanded)
            if !isExpanded { showsEmojiPanel = false }
            if !isExpanded {
                showGiphy = false
                mode = .plain
                tall = false
                onCollapse?()
            }
        }
        .onAppear {
            if expandsOnAppear && isAuthenticated { withAnimation(.quicker) { expanded = true } }
        }
        .onChange(of: collapseRequest) { _, _ in
            withAnimation(.quicker) { expanded = false }
        }
        .onChange(of: focusRequest) { _, _ in
            guard isAuthenticated else { return }
            if expanded { focused = true } else { withAnimation(.quicker) { expanded = true } }
        }
        .onChange(of: replyingTo) { _, target in
            // Tapping "回复" on a post opens the composer aimed at that user.
            if target != nil { withAnimation(.quicker) { expanded = true } }
        }
        .onChange(of: text) { _, newValue in
            // Set from outside (a 草稿箱 reply draft): shown with site emoji as images.
            if !newValue.isEmpty, newValue != ComposerEmojiCodec.plain(rich) {
                rich = ComposerEmojiCodec.inflate(AttributedString(newValue))
                return
            }
            // Parent cleared the draft after a successful send → reset + close.
            if newValue.isEmpty {
                rich = AttributedString()
                imageAttachments = []
                gifAttachments = []
                discardVideo()
                selection = 0..<0
                withAnimation(.quicker) { expanded = false }
            }
        }
        .onChange(of: pickerItem) { _, item in
            guard let item else { return }
            Task { await ingestPickedImage(item) }
        }
        .onChange(of: videoPickerItem) { _, item in
            guard let item else { return }
            ingestPickedVideo(item)
        }
        .fileImporter(
            isPresented: $isImportingVideoFile,
            allowedContentTypes: ComposeVideoSource.importableTypes
        ) { result in
            ingestImportedVideo(result)
        }
        .fullScreenCover(item: editingImageBinding) { target in
            ImageEditorView(attachment: target.attachment) { edits, data in
                applyEdit(edits, exportedData: data, to: target.attachment.id)
            }
        }
    }

    // MARK: Collapsed bar

    /// A floating glass capsule, not a docked bar: the same treatment as the
    /// reader's own header pills, so the two ends of the screen match and the
    /// content stays visible behind it. Tapping still just expands.
    private var collapsedBar: some View {
        Button {
            if let onBlocked {
                onBlocked()
            } else if isAuthenticated {
                withAnimation(.quicker) { expanded = true }
            } else {
                onRequestLogin?()
            }
        } label: {
            HStack(spacing: 10) {
                // Leading glyph, as on the reference: it says "add something"
                // before the placeholder has to.
                Image(systemName: "plus")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.textMuted)

                Text(collapsedText)
                    .font(Theme.body(15))
                    .foregroundStyle(plainText.isEmpty ? Theme.textMuted : Theme.text)
                    .lineLimit(1)

                Spacer(minLength: 0)
            }
            .padding(.leading, 16)
            .padding(.trailing, 52)
            .frame(height: FloatingHeader.controlHeight)
            .padding(.vertical, 7)
            .contentShape(Capsule())
        }
        .buttonStyle(.pressable)
        // Guests can tap it too: it asks them to sign in.
        // Straight to the emoji panel from the bar, as on Android: a reply
        // that is only an emoji shouldn't need the keyboard first.
        .overlay(alignment: .trailing) {
            Button {
                if let onBlocked {
                    onBlocked()
                    return
                }
                showsEmojiPanel = true
                withAnimation(.quicker) { expanded = true }
                focused = true
            } label: {
                Image(systemName: "face.smiling")
                    .font(.system(size: 18, weight: .regular))
                    .foregroundStyle(Theme.textMuted)
                    .frame(width: 44, height: FloatingHeader.controlHeight + 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .disabled(!isAuthenticated)
            .padding(.trailing, 6)
            .accessibilityLabel(AppString("表情"))
        }
        // `.interactive()` is what gives the glass its press response, the same
        // as the header capsules.
        .glassSurface(tint: FloatingHeader.glassTint, interactive: true)
        .shadow(color: FloatingHeader.shadow, radius: 9, y: 6)
        .padding(.horizontal, FloatingHeader.horizontalInset)
        // Reaches down into the home-indicator strip, the way a floating bar
        // does — but only part of the way, so the capsule never sits under the
        // indicator itself. Clamped, because a device with a home button has no
        // inset to borrow and a negative padding there would clip the capsule.
        .padding(.bottom, -min(UIApplication.bottomSafeAreaInset * 0.55, 14))
    }

    private var collapsedText: String {
        if !plainText.isEmpty { return ComposerEmojiCodec.plain(rich) }
        let count = imageAttachments.count + gifAttachments.count + (videoAttachment == nil ? 0 : 1)
        if count > 0 { return AppString("已添加 \(count) 个附件") }
        if let blockedText { return blockedText }
        return isAuthenticated ? AppString("加入讨论") : AppString("登录后参与讨论")
    }

    // MARK: Expanded composer

    private var expandedComposer: some View {
        VStack(spacing: 0) {
            dragHandle
            panelHeader
            if !mentions.suggestions.isEmpty {
                MentionSuggestionBar(suggestions: mentions.suggestions) { pick($0) }
            }
            editor
            if !imageAttachments.isEmpty {
                ComposeAttachmentStrip(
                    attachments: imageAttachments,
                    onTap: { editingImageID = $0.id },
                    onDelete: { removeImage($0.id) },
                    onRetry: { retryUpload($0.id) }
                )
            }
            if !gifAttachments.isEmpty { gifAttachmentRow }
            if let video = videoAttachment {
                ComposeVideoTile(
                    attachment: video,
                    onTap: {},
                    onDelete: { discardVideo() },
                    onRetry: { Task { await uploadVideo() } }
                )
                .padding(.horizontal, 12)
                .padding(.top, 6)
            }
            if let videoNotice {
                Text(videoNotice)
                    .font(Theme.body(12))
                    .foregroundStyle(Theme.danger)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
            }
            // Replies with AFF links need #AFF too (no tag).
            if OffsiteLinkDetector.hasOffsiteLink(plainText) {
                AffLinkHint()
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
            }
            toolbar
            if showGiphy {
                giphyPanel
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }

    private func replyTargetHeader(_ username: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "arrowshape.turn.up.left.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.accent)
            Text("回复 \(username)")
                .font(Theme.body(13, weight: .semibold))
                .foregroundStyle(Theme.text)
                .lineLimit(1)
            Spacer(minLength: 0)
            Button {
                onClearReplyTarget?()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(Theme.textFaint)
            }
            .buttonStyle(.pressable)
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    /// 评论这条帖子, or who the reply goes to, and a way to fold the panel.
    private var panelHeader: some View {
        HStack(spacing: 8) {
            Text(replyingTo.map { AppString("回复 \($0)") } ?? AppString("评论这条帖子"))
                .font(Theme.body(16, weight: .bold))
                .foregroundStyle(Theme.text)
                .lineLimit(1)
            if replyingTo != nil {
                Button {
                    onClearReplyTarget?()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(Theme.textFaint)
                }
                .buttonStyle(.pressable)
                .accessibilityLabel(AppString("改为评论帖子"))
            }
            Spacer(minLength: 0)
            Button {
                withAnimation(.quicker) { expanded = false }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .frame(width: 36, height: 36)
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(AppString("收起"))
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
    }

    /// Types the trigger for a mention (@), a tag (#) or a node ($) at the
    /// caret, so the completion takes over from there.
    private func insertTrigger(_ trigger: String) {
        let characters = rich.characters
        let count = characters.count
        let lower = characters.index(characters.startIndex, offsetBy: min(selection.lowerBound, count))
        let upper = characters.index(characters.startIndex, offsetBy: min(selection.upperBound, count))
        // A trigger only counts after whitespace or punctuation (the server's
        // rule too), so one tapped right after a word gets a space first.
        var inserted = trigger
        if lower > characters.startIndex {
            let before = characters[characters.index(before: lower)]
            if before.isLetter || before.isNumber || "_@#$".contains(before) { inserted = " " + trigger }
        }
        rich.replaceSubrange(lower..<upper, with: AttributedString(inserted))
        text = ComposerEmojiCodec.plain(rich)
        setCaret(to: min(selection.lowerBound, count) + inserted.count)
        showsEmojiPanel = false
        focused = true
    }

    private func triggerTool(_ symbol: String, label: String) -> some View {
        Button { insertTrigger(symbol) } label: {
            Text(symbol)
                .font(Theme.body(19, weight: .semibold))
                .foregroundStyle(Theme.text)
                .frame(width: 34, height: 34)
        }
        .buttonStyle(.pressable)
        .disabled(!isAuthenticated)
        .accessibilityLabel(label)
    }

    private var hintLine: some View {
        // One string rather than three Texts in an HStack: split across
        // separate views the words cannot be reordered, and every language
        // places "community guidelines" differently in the sentence. The
        // middle span was only tinted, never tappable, so inlining it loses
        // nothing — and the three-part version read as a duplicated
        // "请在评论时遵守 社区规则 评论时。".
        Text("请在评论时遵守社区规则。")
            .font(Theme.body(12))
        .foregroundStyle(Theme.textMuted)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.top, 10)
    }

    private var dragHandle: some View {
        Capsule()
            .fill(Theme.divider)
            .frame(width: 40, height: 5)
            .frame(maxWidth: .infinity)
            .frame(height: 20)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 3)
                    .onChanged { value in
                        if !isDragging {
                            isDragging = true
                            dragBaseHeight = restingHeight
                            previewHeight = dragBaseHeight
                        }
                        // Against the captured anchor, never a freshly measured
                        // one, so the height follows the finger exactly.
                        previewHeight = min(
                            max(minHeight - 30, dragBaseHeight - value.translation.height),
                            maxHeight + 20
                        )
                    }
                    .onEnded { value in
                        let travel = value.translation.height
                        withAnimation(.snappy(duration: 0.28)) {
                            isDragging = false
                            if travel > collapseThreshold {
                                expanded = false
                                tall = false
                            } else if travel < -collapseThreshold {
                                tall = true
                            }
                        }
                    }
            )
    }

    private var bodyEditor: some View {
        ComposerTextEditor(
            text: $rich,
            selection: $selection,
            isFocused: $focused,
            showsEmojiPanel: $showsEmojiPanel,
            style: .reply(),
            isEditable: isAuthenticated,
            proxy: editorProxy
        )
    }

    private var editor: some View {
        ZStack(alignment: .topLeading) {
            if plainText.isEmpty {
                Text(isAuthenticated ? AppString("友善交流，对事不对人") : AppString("登录后参与讨论"))
                    .font(Theme.body(15))
                    .foregroundStyle(Theme.textFaint)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 8)
                    .allowsHitTesting(false)
            }
            bodyEditor
                // Both, because a token depends on the caret as much as on the
                // text: moving into an existing `@name` should offer it again.
                .onChange(of: rich) { _, _ in refreshMentions() }
                .onChange(of: caretOffset) { _, _ in refreshMentions() }
        }
        .frame(height: currentHeight)
        .padding(.horizontal, 12)
        .background {
            // Each emoji measured as one wide glyph, which is what it draws as.
            Text(plainText.isEmpty ? " " : plainText.replacingOccurrences(of: "\u{FFFC}", with: "国"))
                .font(Theme.body(15))
                .padding(.horizontal, 5)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(key: EditorHeightKey.self, value: geo.size.height)
                    }
                )
                .hidden()
        }
        .onPreferenceChange(EditorHeightKey.self) { measured in
            // Ignored mid-drag: this is measured inside the frame the drag is
            // driving, so letting it through would fight the gesture. The next
            // resting state picks up whatever the text needs.
            guard !isDragging else { return }
            naturalHeight = measured
        }
    }

    // MARK: Attachments

    private var gifAttachmentRow: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 12) {
                ForEach(gifAttachments) { gif in
                    ZStack(alignment: .topTrailing) {
                        CachedRemoteImage(url: gif.previewURL) { image in
                            image.resizable().scaledToFill()
                        } placeholder: {
                            Rectangle().fill(Theme.neutral300)
                        }
                        .frame(width: 96, height: 96)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.cornerLarge, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: Theme.cornerLarge, style: .continuous)
                                .strokeBorder(Theme.divider, lineWidth: 1)
                        }

                        Button {
                            gifAttachments.removeAll { $0.id == gif.id }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 24, height: 24)
                                .background(Color.black.opacity(0.72), in: Circle())
                                .overlay(Circle().strokeBorder(.white.opacity(0.9), lineWidth: 1.5))
                        }
                        .buttonStyle(.pressable)
                        .offset(x: 8, y: -8)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 10)
            .padding(.trailing, 10)
            .padding(.bottom, 2)
        }
        .scrollIndicators(.hidden)
    }

    // MARK: Toolbar

    @ViewBuilder
    private var toolbar: some View {
        HStack(spacing: 4) {
            switch mode {
            case .plain: plainTools
            case .formatting:
                formattingTools
            }
            Spacer(minLength: 8)
            submitButton
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var plainTools: some View {
        HStack(spacing: 2) {
            // The editor draws emphasis on every system now.
            do {
                Button {
                    withAnimation(.quicker) { mode = .formatting }
                } label: {
                    Text("Aa")
                        .font(Theme.body(16, weight: .semibold))
                        .foregroundStyle(Theme.text)
                        .frame(width: 40, height: 34)
                }
                .buttonStyle(.pressable)
                .disabled(!isAuthenticated)
            }
            triggerTool("@", label: AppString("提到用户"))
            triggerTool("#", label: AppString("标签"))
            triggerTool("$", label: AppString("节点"))
            // Swaps with the keyboard: shows the keyboard glyph while the
            // panel is up.
            Button { toggleEmojiPanel() } label: {
                Image(systemName: showsEmojiPanel && focused ? "keyboard" : "face.smiling")
                    .font(.system(size: 18, weight: .regular))
                    .foregroundStyle(Theme.text)
                    .frame(width: 34, height: 34)
            }
            .buttonStyle(.pressable)
            .disabled(!isAuthenticated)
            .accessibilityLabel(showsEmojiPanel && focused ? AppString("键盘") : AppString("表情"))

            PhotosPicker(selection: $pickerItem, matching: .images) {
                Group {
                    if isUploadingImage {
                        ProgressView().tint(Theme.accent)
                    } else {
                        Image(systemName: "photo")
                            .font(.system(size: 17, weight: .medium))
                    }
                }
                .foregroundStyle(hasImage ? Theme.textFaint : Theme.text)
                .frame(width: 34, height: 34)
            }
            .disabled(!isAuthenticated || isUploadingImage || hasImage)

            Menu {
                PhotosPicker(selection: $videoPickerItem, matching: .videos, preferredItemEncoding: .compatible) {
                    Label(AppString("从相册选择"), systemImage: "photo.on.rectangle")
                }
                Button {
                    isImportingVideoFile = true
                } label: {
                    Label(AppString("从文件选择"), systemImage: "folder")
                }
            } label: {
                Group {
                    if isPreparingVideo {
                        ProgressView().tint(Theme.accent)
                    } else {
                        Image(systemName: "play.rectangle")
                            .font(.system(size: 17, weight: .medium))
                    }
                }
                .foregroundStyle(hasVideo ? Theme.textFaint : Theme.text)
                .frame(width: 34, height: 34)
            }
            .disabled(!isAuthenticated || hasVideo)
            .accessibilityLabel(AppString("视频"))


        }
    }

    private var formattingTools: some View {
        let active = currentEmphasis
        return HStack(spacing: 2) {
            iconTool("xmark") { withAnimation(.quicker) { mode = .plain } }
            iconTool("bold", isActive: active & Emphasis.bold != 0) { toggleEmphasis(Emphasis.bold) }
            iconTool("italic", isActive: active & Emphasis.italic != 0) { toggleEmphasis(Emphasis.italic) }
            iconTool("strikethrough", isActive: active & Emphasis.strike != 0) { toggleEmphasis(Emphasis.strike) }
        }
    }

    private var submitButton: some View {
        Button {
            text = exportMarkdown()
            onSubmit()
        } label: {
            Group {
                if isSubmitting {
                    ProgressView().tint(Theme.accent)
                } else {
                    Text(AppString("发送")).font(Theme.body(14, weight: .semibold))
                }
            }
            .foregroundStyle(canSubmit ? Theme.onAccent : Theme.textMuted)
            .padding(.horizontal, 16)
            .frame(height: 34)
            .background(canSubmit ? Theme.accentFill : Theme.surface, in: Capsule())
        }
        .buttonStyle(.pressable)
        .disabled(!canSubmit)
    }

    private func iconTool(_ systemName: String, isActive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(isActive ? Theme.accent : Theme.text)
                .frame(width: 38, height: 34)
                .background(isActive ? Theme.accent.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: Theme.cornerSmall, style: .continuous))
        }
        .buttonStyle(.pressable)
    }

    private var toolDivider: some View {
        Rectangle()
            .fill(Theme.divider)
            .frame(width: 1, height: 20)
            .padding(.horizontal, 4)
    }

    // MARK: Rich-text formatting

    private var currentEmphasis: Int { editorProxy.activeEmphasis }

    private func toggleEmphasis(_ flag: Int) {
        let active = (currentEmphasis & flag) != 0
        guard !selection.isEmpty else {
            // Caret only: what gets typed next.
            let mask = active ? (currentEmphasis & ~flag) : (currentEmphasis | flag)
            editorProxy.setTypingEmphasis(mask)
            focused = true
            return
        }
        let characters = rich.characters
        let count = characters.count
        let lower = characters.index(characters.startIndex, offsetBy: min(selection.lowerBound, count))
        let upper = characters.index(characters.startIndex, offsetBy: min(selection.upperBound, count))
        var updated = rich
        for run in updated[lower..<upper].runs {
            guard run[ComposerEmojiAttribute.self] == nil else { continue }
            var mask = run.emphasis ?? 0
            mask = active ? (mask & ~flag) : (mask | flag)
            updated[run.range].emphasis = mask == 0 ? nil : mask
        }
        rich = updated
        focused = true
    }

    /// Serialises the rich text (plus attachments) to Discourse markdown.
    private func exportMarkdown() -> String {
        var out = ""
        let flat = ComposerEmojiCodec.flatten(rich)
        for run in flat.runs {
            let piece = String(flat[run.range].characters)
            guard !piece.isEmpty else { continue }
            out += wrapEmphasis(piece, mask: run.emphasis ?? 0)
        }
        var result = out.trimmingCharacters(in: .whitespacesAndNewlines)
        for attachment in imageAttachments {
            if let markdown = attachment.markdown {
                result += (result.isEmpty ? "" : "\n\n") + markdown
            }
        }
        for gif in gifAttachments {
            result += (result.isEmpty ? "" : "\n\n") + gif.markdown
        }
        // On a paragraph of its own: that's the only place the server embeds it.
        if let marker = videoAttachment?.upload.composerURLString {
            result += (result.isEmpty ? "" : "\n\n") + marker
        }
        return result
    }

    /// Wraps a run in markdown, keeping surrounding whitespace outside the tokens.
    private func wrapEmphasis(_ text: String, mask: Int) -> String {
        guard mask != 0 else { return text }
        let leading = String(text.prefix { $0 == " " || $0 == "\n" })
        let trailing = String(text.reversed().prefix { $0 == " " || $0 == "\n" }.reversed())
        let core = String(text.dropFirst(leading.count).dropLast(trailing.count))
        guard !core.isEmpty else { return text }
        var wrapped = core
        if mask & Emphasis.strike != 0 { wrapped = "~~\(wrapped)~~" }
        if mask & Emphasis.italic != 0 { wrapped = "*\(wrapped)*" }
        if mask & Emphasis.bold != 0 { wrapped = "**\(wrapped)**" }
        return leading + wrapped + trailing
    }

    // MARK: Giphy panel

    private var giphyPanel: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.textMuted)
                TextField("搜索 GIF…", text: $gifQuery)
                    .font(Theme.body(15))
                    .tint(Theme.accent)
                    .autocorrectionDisabled()
                    .onChange(of: gifQuery) { _, _ in scheduleGifSearch() }
                if isSearchingGifs { ProgressView().tint(Theme.accent) }
                Button {
                    withAnimation(.quicker) { showGiphy = false }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.textMuted)
                }
                .buttonStyle(.pressable)
            }
            .padding(.horizontal, 14)
            .frame(height: 40)
            .background(Theme.surface, in: Capsule())
            .padding(.horizontal, 12)

            ScrollView(.horizontal) {
                LazyHStack(spacing: 8) {
                    ForEach(gifs) { gif in
                        Button { insertGif(gif) } label: {
                            CachedRemoteImage(url: gif.url) { image in
                                image.resizable().scaledToFill()
                            } placeholder: {
                                Rectangle().fill(Theme.neutral300)
                            }
                            .frame(width: 130, height: 130)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.cornerMedium, style: .continuous))
                        }
                        .buttonStyle(.pressable)
                    }
                }
                .padding(.horizontal, 12)
            }
            .scrollIndicators(.hidden)
            .frame(height: 138)

            if gifs.isEmpty, !isSearchingGifs {
                Text(gifQuery.count < 2 ? AppString("输入关键词搜索 GIF") : AppString("没有找到 GIF"))
                    .font(Theme.body(12))
                    .foregroundStyle(Theme.textMuted)
                    .frame(maxWidth: .infinity)
                    .frame(height: 138)
            }
        }
        .padding(.bottom, 8)
    }

    // MARK: Image (editable, mirrors the topic composer)

    private func ingestPickedImage(_ item: PhotosPickerItem) async {
        isUploadingImage = true
        defer { isUploadingImage = false; pickerItem = nil }
        guard let data = try? await item.loadTransferable(type: Data.self), !data.isEmpty,
              let size = await ImageEditRenderer.pixelSize(of: data) else { return }

        let type = item.supportedContentTypes.first { $0.conforms(to: .image) } ?? .jpeg
        let ext = type.preferredFilenameExtension ?? "jpg"
        let attachment = ComposeImageAttachment(
            originalData: data,
            pixelSize: size,
            fileName: "nodeloc-image-\(UUID().uuidString).\(ext)",
            mimeType: type.preferredMIMEType ?? "image/jpeg"
        )
        imageAttachments.append(attachment)
        await uploadImageAttachment(id: attachment.id)
    }

    /// Uploads the attachment's current bytes (original, or the composite after
    /// an edit) and threads the result through its upload state.
    private func uploadImageAttachment(id: UUID) async {
        guard let index = imageAttachments.firstIndex(where: { $0.id == id }) else { return }
        let attachment = imageAttachments[index]
        let payload = attachment.uploadedData ?? attachment.originalData
        let previousURL = attachment.upload.composerURLString
        imageAttachments[index].upload = .uploading

        do {
            let upload = try await DiscourseClient().uploadComposerMedia(
                data: payload,
                fileName: attachment.fileName,
                mimeType: attachment.mimeType
            )
            guard let url = upload.composerURLString else { throw DiscourseError.badResponse(0) }
            guard let current = imageAttachments.firstIndex(where: { $0.id == id }) else { return }
            imageAttachments[current].upload = .ready(url)
        } catch {
            guard let current = imageAttachments.firstIndex(where: { $0.id == id }) else { return }
            if let previousURL {
                imageAttachments[current].upload = .ready(previousURL)
            } else {
                imageAttachments[current].upload = .failed(
                    (error as? UploadPrivacyError)?.errorDescription ?? AppString("上传失败，点按重试")
                )
            }
        }
    }

    // MARK: Video

    private func ingestPickedVideo(_ item: PhotosPickerItem) {
        guard !hasVideo else { videoPickerItem = nil; return }
        prepareVideo {
            // As a file: a long video loaded as `Data` would sit whole in memory.
            guard let picked = try await item.loadTransferable(type: PickedVideoFile.self) else {
                throw ComposeVideoSource.Failure.unreadable
            }
            return picked.url
        }
    }

    private func ingestImportedVideo(_ result: Result<URL, Error>) {
        guard case .success(let url) = result, !hasVideo else { return }
        prepareVideo {
            try await Task.detached(priority: .userInitiated) {
                try ComposeVideoSource.copyImported(url)
            }.value
        }
    }

    private func prepareVideo(_ copy: @escaping () async throws -> URL) {
        isPreparingVideo = true
        videoNotice = nil
        Task {
            defer {
                isPreparingVideo = false
                videoPickerItem = nil
            }
            do {
                let localURL = try await copy()
                videoAttachment = try await ComposeVideoSource.attachment(forTemporaryFile: localURL)
            } catch let failure as ComposeVideoSource.Failure {
                videoNotice = failure.errorDescription
                return
            } catch {
                videoNotice = AppString("无法读取所选视频。")
                return
            }
            await uploadVideo()
        }
    }

    /// Uploads the video file with progress; the tile shows how far it got.
    private func uploadVideo() async {
        guard let attachment = videoAttachment else { return }
        let id = attachment.id
        videoAttachment?.upload = .uploading
        videoAttachment?.uploadProgress = 0
        do {
            let video = try await DiscourseClient().uploadVideo(
                fileURL: attachment.uploadURL,
                fileName: attachment.fileName,
                mimeType: attachment.mimeType
            ) { fraction in
                Task { @MainActor in
                    guard videoAttachment?.id == id, videoAttachment?.upload == .uploading else { return }
                    let rounded = (fraction * 100).rounded(.down) / 100
                    if videoAttachment?.uploadProgress != rounded { videoAttachment?.uploadProgress = rounded }
                }
            }
            guard videoAttachment?.id == id else { return }
            videoAttachment?.upload = .ready(ComposeVideoSource.marker(sha1: video.sha1))
            videoAttachment?.videoSHA1 = video.sha1
        } catch {
            guard videoAttachment?.id == id else { return }
            videoAttachment?.upload = .failed(ComposeStore.uploadFailureText(error))
        }
        videoAttachment?.uploadProgress = nil
    }

    /// Drops the video and its temp file.
    private func discardVideo() {
        VideoExporter.discard(videoAttachment?.sourceURL)
        videoAttachment = nil
        videoNotice = nil
    }

    private func removeImage(_ id: UUID) {
        imageAttachments.removeAll { $0.id == id }
        ComposeThumbnailCache.shared.removeAll(forAttachment: id)
    }

    private func retryUpload(_ id: UUID) {
        Task { await uploadImageAttachment(id: id) }
    }

    /// Commits an edit: stores the new stack, swaps in the composite, re-uploads.
    private func applyEdit(_ edits: ImageEditStack, exportedData: Data?, to id: UUID) {
        guard let index = imageAttachments.firstIndex(where: { $0.id == id }) else { return }
        imageAttachments[index].edits = edits
        imageAttachments[index].editsRevision += 1
        ComposeThumbnailCache.shared.removeAll(forAttachment: id)
        guard let exportedData else { return }
        imageAttachments[index].uploadedData = exportedData
        Task { await uploadImageAttachment(id: id) }
    }

    private var editingImageBinding: Binding<ComposeEditorTarget?> {
        Binding {
            guard let id = editingImageID,
                  let attachment = imageAttachments.first(where: { $0.id == id })
            else { return nil }
            return ComposeEditorTarget(attachment: attachment)
        } set: { target in
            editingImageID = target?.attachment.id
        }
    }

    private func scheduleGifSearch() {
        gifSearchTask?.cancel()
        let query = gifQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.count >= 2 else { gifs = []; return }
        gifSearchTask = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            await searchGifs(query)
        }
    }

    private func searchGifs(_ query: String) async {
        isSearchingGifs = true
        defer { isSearchingGifs = false }
        guard let response = try? await DiscourseClient().klipySearch(query: query) else {
            gifs = []
            return
        }
        gifs = (response.results ?? []).compactMap(GifItem.init)
    }

    private func insertGif(_ gif: GifItem) {
        gifAttachments.append(
            GifAttachment(
                previewURL: gif.url,
                markdown: "![\(gif.title)|\(gif.width)x\(gif.height)](\(gif.url.absoluteString))"
            )
        )
        withAnimation(.quicker) { showGiphy = false }
    }

    // MARK: Models

    struct GifAttachment: Identifiable {
        let id = UUID()
        let previewURL: URL
        let markdown: String
    }

    struct GifItem: Identifiable {
        let id = UUID()
        let title: String
        let url: URL
        let width: Int
        let height: Int

        init?(_ gif: KlipySearchResponse.KlipyGif) {
            let format = gif.mediaFormats?["gif"] ?? gif.mediaFormats?.values.first
            guard let raw = format?.url, let url = URL(string: raw) else { return nil }
            self.title = gif.title ?? "gif"
            self.url = url
            self.width = format?.dims?.first ?? 0
            self.height = format?.dims?.last ?? 0
        }
    }
}
