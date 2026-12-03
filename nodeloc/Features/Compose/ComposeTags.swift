//
//  ComposeTags.swift
//  nodeloc
//
//  Tags on a new topic (App-iOS-Compose, -ComposeTags), and the AFF line the
//  scheme asks for: when the body has an off-site link, one line saying how
//  AFF / invite links must be marked. The app never decides whether a link is
//  AFF; it only reminds, and puts the AFF tag first in the chooser.
//
//  The node's requirements come from `GET /api/v1/nodes/{slug}` `posting`
//  (`min_tags`, `tags_restricted`, `tag_options`); the server is the one that
//  enforces them.
//

import SwiftUI

/// `GET /api/v1/nodes/{slug}` → `posting`.
nonisolated struct NLNodePosting: Codable, Sendable, Equatable {
    let minTags: Int?
    let tagsRestricted: Bool?
    let tagOptions: [String]?
}

private nonisolated struct NLNodePostingEnvelope: Codable, Sendable {
    let posting: NLNodePosting?
}

private nonisolated struct NLNodeTagList: Codable, Sendable {
    nonisolated struct Tag: Codable, Sendable {
        let name: String
        let topicCount: Int?
    }
    let tags: [Tag]
}

extension DiscourseClient {
    /// `GET /api/v1/tags?q=&limit=&node=` — site tags matching `query`, most
    /// used first; with no query, the most used overall.
    func searchTags(_ query: String, node: String?, limit: Int = 12) async -> [String] {
        var items = [URLQueryItem(name: "limit", value: String(limit))]
        if !query.isEmpty { items.append(URLQueryItem(name: "q", value: query)) }
        if let node, !node.isEmpty { items.append(URLQueryItem(name: "node", value: node)) }
        guard let list: NLNodeTagList = try? await get("api/v1/tags", query: items) else { return [] }
        return list.tags.map(\.name)
    }

    func nodePosting(slug: String) async throws -> NLNodePosting? {
        let envelope: NLNodePostingEnvelope = try await get("api/v1/nodes/\(Self.pathEscape(slug))")
        return envelope.posting
    }

    /// The tags a topic in this node may take: the node's own list when it
    /// restricts them, else the ones in use there, most used first.
    func nodeTagChoices(slug: String, posting: NLNodePosting?) async -> [String] {
        if posting?.tagsRestricted == true, let options = posting?.tagOptions, !options.isEmpty {
            return options
        }
        guard let list: NLNodeTagList = try? await get("api/v1/nodes/\(Self.pathEscape(slug))/tags") else {
            return posting?.tagOptions ?? []
        }
        return list.tags.sorted { ($0.topicCount ?? 0) > ($1.topicCount ?? 0) }.map(\.name)
    }
}

/// Whether text has a link to somewhere other than this site.
enum OffsiteLinkDetector {
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    static func hasOffsiteLink(_ text: String) -> Bool {
        guard let detector, !text.isEmpty else { return false }
        let range = NSRange(text.startIndex..., in: text)
        for match in detector.matches(in: text, range: range) {
            guard let url = match.url, let host = url.host?.lowercased() else { continue }
            if url.scheme == "mailto" { continue }
            if host == "nodeloc.com" || host.hasSuffix(".nodeloc.com") { continue }
            return true
        }
        return false
    }
}

/// 含 AFF / 邀请链接的请在链接前写 #AFF，主题还要加 AFF 标签；推广请发到推广节点。
struct AffLinkHint: View {
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "link")
                .font(.system(size: 14, weight: .semibold))
                .padding(.top, 2)
            (Text(AppString("含 AFF / 邀请链接的请在链接前写 ")) + Text("#AFF").bold().foregroundColor(Theme.text)
                + Text(AppString("，主题还要加 AFF 标签；推广请发到推广节点。")))
                .font(Theme.body(13))
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(Theme.textMuted)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

/// The row under the composer's title bar: the chosen tags and 「+ 标签」.
struct ComposeTagRow: View {
    let tags: [String]
    let onAdd: () -> Void
    /// Takes a tag off right here — tapping the chip or its ×.
    var onRemove: ((String) -> Void)? = nil

    var body: some View {
        FlowLayout(spacing: 6) {
            ForEach(tags, id: \.self) { tag in
                Button { onRemove?(tag) } label: {
                    HStack(spacing: 2) {
                        TagLookChip(name: tag)
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(Theme.textFaint)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .accessibilityLabel(AppString("移除标签 \(tag)"))
            }
            Button(action: onAdd) {
                HStack(spacing: 3) {
                    Image(systemName: "plus").font(.system(size: 11, weight: .bold))
                    Text(AppString("标签"))
                }
                .font(Theme.body(12, weight: .medium))
                .foregroundStyle(Theme.textMuted)
                .padding(.horizontal, 9)
                .frame(height: 24)
                .overlay(Capsule().strokeBorder(Theme.divider, lineWidth: 1))
                .contentShape(Capsule())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(AppString("选标签"))
        }
    }
}

/// 选标签: the picked tags on top, then search-or-create, then the node's own
/// tags and the site's popular ones. AFF sits first when the body has an
/// off-site link.
///
/// Works on a draft: 完成 hands it back, 取消 drops it.
struct ComposeTagPicker: View {
    let nodeSlug: String
    let options: [String]
    let minTags: Int
    let hasOffsiteLink: Bool
    /// The node allows only its own list (`tags_restricted`): no search, no
    /// new tags. Otherwise any tag (≤ 20 characters, letters, digits, _ + . -)
    /// is accepted, up to five (content/topics.go `cleanTags`).
    var restricted = false
    @Binding var selected: [String]

    @State private var draft: [String] = []
    @State private var didLoadDraft = false
    @State private var query = ""
    @State private var results: [String] = []
    /// The query `results` answer, so a stale list never hides 新建.
    @State private var resultsQuery = ""
    /// The site's most used tags (the node's first when it has any).
    @State private var popular: [String] = []
    @FocusState private var searchFocused: Bool

    @Environment(\.dismiss) private var dismiss
    private static let maximum = 5
    private static let maxLength = 20
    private static let aff = "AFF"

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ModSheetHeader(title: AppString("选标签"), onCancel: { dismiss() })
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        if hasOffsiteLink { affCard }
                        selectedSection
                        if restricted {
                            restrictedNote
                        } else {
                            searchSection
                        }
                        if trimmedQuery.isEmpty || restricted {
                            listSections
                        }
                    }
                    .padding(.horizontal, AdminTheme.inset)
                    .padding(.top, 8)
                    .padding(.bottom, 24)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .background(AdminTheme.pageBg)
            .safeAreaInset(edge: .bottom, spacing: 0) { doneBar }
        }
        .standardSheet([.medium, .large])
        .onAppear {
            guard !didLoadDraft else { return }
            didLoadDraft = true
            draft = selected
        }
        .task {
            // Site-wide tags are open to every node that doesn't restrict
            // its own: the node's tags first, then the most used overall.
            if !restricted {
                popular = await DiscourseClient().searchTags("", node: nodeSlug.isEmpty ? nil : nodeSlug, limit: 20)
            }
        }
        .task(id: trimmedQuery) {
            let term = trimmedQuery
            guard !term.isEmpty, !restricted else { results = []; resultsQuery = ""; return }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let found = await DiscourseClient().searchTags(term, node: nodeSlug.isEmpty ? nil : nodeSlug, limit: 12)
            guard !Task.isCancelled else { return }
            results = found
            resultsQuery = term
        }
    }

    // MARK: Sections

    @ViewBuilder
    private var selectedSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            ModSectionLabel(
                title: AppString("已选"),
                note: minTags > 0
                    ? AppString("\(draft.count)/\(Self.maximum) · 至少 \(minTags) 个")
                    : AppString("\(draft.count)/\(Self.maximum)")
            )
            if draft.isEmpty {
                Text(restricted ? AppString("从下面选") : AppString("从下面选，或输入新建"))
                    .font(Theme.body(13))
                    .foregroundStyle(Theme.textFaint)
                    .frame(height: 36, alignment: .leading)
            } else {
                FlowLayout(spacing: 8) {
                    ForEach(draft, id: \.self) { tag in
                        Button { toggle(tag) } label: {
                            HStack(spacing: 4) {
                                TagLookChip(name: tag, size: .filter)
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 16))
                                    .foregroundStyle(Theme.textFaint)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.pressable)
                        .accessibilityLabel(AppString("移除标签 \(tag)"))
                    }
                }
            }
        }
    }

    private var restrictedNote: some View {
        Label(AppString("n/\(nodeSlug) 只能用它自己的标签"), systemImage: "lock")
            .font(Theme.body(13))
            .foregroundStyle(Theme.textMuted)
    }

    private var searchSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            searchField
            if !trimmedQuery.isEmpty {
                createRow
                let matches = resultsQuery == trimmedQuery ? results : []
                if !matches.isEmpty {
                    FlowLayout(spacing: 8) {
                        ForEach(matches, id: \.self) { tag in chip(tag) }
                    }
                } else if resultsQuery == trimmedQuery {
                    Text(AppString("没有叫这个的标签"))
                        .font(Theme.body(13))
                        .foregroundStyle(Theme.textFaint)
                }
            }
        }
    }

    /// 新建 as its own full-width row, right under the field, or why the
    /// text can't be a tag — never silently missing.
    @ViewBuilder
    private var createRow: some View {
        let candidate = normalizedQuery
        if let problem = createProblem(candidate) {
            Label(problem, systemImage: "exclamationmark.circle")
                .font(Theme.body(13))
                .foregroundStyle(Theme.textMuted)
                .fixedSize(horizontal: false, vertical: true)
        } else if !isKnown(candidate) {
            Button { commitQuery() } label: {
                HStack(spacing: 10) {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 18))
                    (Text(AppString("新建标签 ")) + Text(candidate).bold())
                        .font(Theme.body(15))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: "return")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.accent.opacity(0.6))
                }
                .foregroundStyle(Theme.accent)
                .padding(.horizontal, 14)
                .frame(height: 46)
                .background(Theme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
        }
    }

    @ViewBuilder
    private var listSections: some View {
        let nodeTags = dedupe(options)
        let siteTags = restricted ? [] : dedupe(popular).filter { tag in
            !nodeTags.contains { $0.caseInsensitiveCompare(tag) == .orderedSame }
        }
        if !nodeSlug.isEmpty, !nodeTags.isEmpty {
            tagSection(title: AppString("n/\(nodeSlug) 的标签"), tags: nodeTags)
        }
        if !siteTags.isEmpty {
            tagSection(title: nodeSlug.isEmpty ? AppString("全站标签") : AppString("全站热门"), tags: siteTags)
        }
        if nodeTags.isEmpty, siteTags.isEmpty, !restricted {
            Text(AppString("这里还没有标签，在上面输入就能新建。"))
                .font(Theme.body(13))
                .foregroundStyle(Theme.textFaint)
        }
    }

    private func tagSection(title: String, tags: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ModSectionLabel(title: title)
            FlowLayout(spacing: 8) {
                ForEach(tags, id: \.self) { tag in chip(tag) }
            }
        }
    }

    private var doneBar: some View {
        let missing = max(minTags - draft.count, 0)
        return VStack(spacing: 6) {
            if missing > 0 {
                Text(AppString("这个节点至少要 \(minTags) 个标签，还差 \(missing) 个"))
                    .font(Theme.body(12))
                    .foregroundStyle(Theme.textMuted)
            }
            ModPillButton(title: AppString("完成 · 已选 \(draft.count) 个"), style: .ink, height: 50) {
                // Typed but not added yet: 完成 takes it along.
                if !trimmedQuery.isEmpty, createProblem(normalizedQuery) == nil, !contains(draft, normalizedQuery) {
                    commitQuery()
                }
                selected = draft
                dismiss()
            }
        }
        .padding(.horizontal, AdminTheme.inset)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .background(AdminTheme.pageBg)
    }

    // MARK: Search and create

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "#＃"))
    }

    /// What 新建 would add: inner spaces become dashes, as the web does.
    private var normalizedQuery: String {
        trimmedQuery
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: "-")
    }

    /// The server's tag rule: up to 20 characters of letters, digits, _ + . -.
    private func createProblem(_ tag: String) -> String? {
        guard !tag.isEmpty else { return nil }
        if tag.count > Self.maxLength {
            return AppString("标签最多 \(Self.maxLength) 个字")
        }
        let allowed = tag.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || "_+.-".unicodeScalars.contains($0)
        }
        if !allowed {
            return AppString("标签只能用文字、数字和 _ + . -")
        }
        if draft.count >= Self.maximum, !contains(draft, tag) {
            return AppString("最多 \(Self.maximum) 个标签，先去掉一个再加")
        }
        return nil
    }

    /// Already a tag on the list or picked: no 新建, the chip itself shows.
    private func isKnown(_ tag: String) -> Bool {
        contains(draft, tag) || (resultsQuery == trimmedQuery && contains(results, tag))
    }

    private func commitQuery() {
        let tag = normalizedQuery
        guard !tag.isEmpty, createProblem(tag) == nil else { return }
        if let existing = results.first(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
            if !contains(draft, existing) { toggle(existing) }
        } else if !contains(draft, tag) {
            toggle(tag)
        }
        query = ""
        searchFocused = true
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "number").foregroundStyle(Theme.textMuted)
            TextField(AppString("搜索或新建标签"), text: $query)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .focused($searchFocused)
                .onSubmit { commitQuery() }
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.textFaint) }
                    .buttonStyle(.plain)
                    .accessibilityLabel(AppString("清空"))
            }
        }
        .font(Theme.body(15))
        .padding(.horizontal, 14)
        .frame(height: 44)
        .background(Theme.bg, in: Capsule())
        .overlay(Capsule().strokeBorder(searchFocused ? Theme.accent.opacity(0.6) : Theme.divider, lineWidth: 1))
    }

    // MARK: AFF

    private var hasAff: Bool { contains(draft, Self.aff) }

    private var affCard: some View {
        HStack(spacing: 12) {
            Text(Self.aff)
                .font(Theme.body(14, weight: .bold))
                .foregroundStyle(AdminTone.amber.text)
                .padding(.horizontal, 12)
                .frame(height: 30)
                .background(Theme.bg, in: Capsule())
            (Text(AppString("帖子里有 AFF / 返利 / 邀请链接或邀请码时")) + Text(AppString("必须加")).bold()
                + Text(AppString("，链接前还要写 #AFF。")))
                .font(Theme.body(13))
                .foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                toggle(Self.aff)
            } label: {
                Text(hasAff ? AppString("已添加") : AppString("添加"))
                    .font(Theme.body(15, weight: .bold))
                    .foregroundStyle(hasAff ? Theme.text : Theme.bg)
                    .padding(.horizontal, 16)
                    .frame(height: 36)
                    .background(hasAff ? Theme.bg : Theme.text, in: Capsule())
            }
            .buttonStyle(.pressable)
        }
        .padding(12)
        .background(AdminTone.amber.fill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: Chips

    private func chip(_ tag: String) -> some View {
        let on = contains(draft, tag)
        return Button {
            toggle(tag)
        } label: {
            HStack(spacing: 5) {
                if on { Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)) }
                Text(tag)
            }
            .font(Theme.body(14, weight: on ? .bold : .medium))
            .foregroundStyle(on ? Theme.bg : Theme.text)
            .padding(.horizontal, 14)
            .frame(height: 36)
            .background(on ? Theme.text : Theme.bg, in: Capsule())
            .overlay { if !on { Capsule().strokeBorder(Color(light: 0xC9D3D8, dark: 0x3A4440), lineWidth: 1) } }
        }
        .buttonStyle(.pressable)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func toggle(_ tag: String) {
        if let index = draft.firstIndex(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
            draft.remove(at: index)
        } else if draft.count < Self.maximum {
            draft.append(tag)
        } else {
            ToastCenter.shared.show(AppString("最多 \(Self.maximum) 个标签，先去掉一个再加。"))
        }
    }

    private func contains(_ list: [String], _ tag: String) -> Bool {
        list.contains { $0.caseInsensitiveCompare(tag) == .orderedSame }
    }

    private func dedupe(_ list: [String]) -> [String] {
        var seen: [String] = []
        for tag in list where !contains(seen, tag) { seen.append(tag) }
        return seen
    }
}
