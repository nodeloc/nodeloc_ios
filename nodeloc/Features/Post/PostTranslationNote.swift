//
//  PostTranslationNote.swift
//  nodeloc
//
//  The mark under a post's body about its language (mobile-api.md 帖子翻译):
//  the 文A glyph and how many languages are ready to read. Tapping opens the
//  language menu: the original, named and marked as such, then the languages
//  the post can be translated into. Picking one switches that post (and, on
//  the first post, the title).
//

import SwiftUI

struct PostTranslationNote: View {
    let translation: PostTranslation
    /// The language picked; nil is the original.
    let onSelect: (String?) -> Void

    var body: some View {
        if translation.isTranslating {
            ProgressView()
                .controlSize(.mini)
                .frame(minHeight: 30)
                .accessibilityLabel(AppString("翻译中…"))
        } else {
            Menu {
                Section {
                    choice(nil) {
                        Text(verbatim: translation.sourceName ?? AppString("原文"))
                        if translation.sourceName != nil { Text(AppString("原文")) }
                    }
                }
                Section(AppString("翻译成")) {
                    ForEach(translation.languages) { language in
                        choice(language.code) { Text(verbatim: language.name) }
                    }
                }
            } label: {
                mark
            }
            .menuOrder(.fixed)
            .buttonStyle(.plain)
            .accessibilityLabel(AppString("翻译"))
            .accessibilityValue(shownName)
        }
    }

    /// One language, ticked while the post is shown in it.
    private func choice(_ locale: String?, @ViewBuilder label: () -> some View) -> some View {
        Toggle(isOn: Binding(
            get: { translation.shownLocale == locale },
            set: { _ in if translation.shownLocale != locale { onSelect(locale) } }
        ), label: label)
    }

    /// Accented while a translation is what's on screen.
    private var mark: some View {
        HStack(spacing: 4) {
            Image(systemName: "translate")
                .font(.system(size: 13, weight: .semibold))
            Text(verbatim: "\(translation.readyCount)")
                .font(Theme.body(12, weight: .semibold))
                .monospacedDigit()
        }
        .foregroundStyle(translation.shownLocale == nil ? Theme.textFaint : Theme.accent)
        .padding(.trailing, 12)
        .frame(minHeight: 30)
        .contentShape(Rectangle())
    }

    private var shownName: String {
        guard let shown = translation.shownLocale else {
            return translation.sourceName.map { AppString("原文（\($0)）") } ?? AppString("原文")
        }
        return translation.languages.first { $0.code == shown }?.name ?? shown
    }
}
