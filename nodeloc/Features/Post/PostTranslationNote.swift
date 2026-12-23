//
//  PostTranslationNote.swift
//  nodeloc
//
//  The mark under a post's body about its language (mobile-api.md 帖子翻译):
//  the 文A glyph and how many languages the post can be read in. Tapping
//  switches that post (and, on the first post, the title) between the
//  translation and the original; on a post in another language that has no
//  stored translation it asks for one, for a signed-in reader.
//

import SwiftUI

struct PostTranslationNote: View {
    let translation: PostTranslation
    let onToggle: () -> Void
    let onTranslate: () -> Void

    var body: some View {
        switch translation.state {
        case .translated(let showingOriginal):
            Button(action: onToggle) {
                // The original and the reader's own language.
                mark(languages: 2, isOn: !showingOriginal)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showingOriginal ? AppString("显示译文") : AppString("显示原文"))
            .accessibilityHint(sourceText(showingOriginal: showingOriginal))
        case .offer:
            Button(action: onTranslate) {
                mark(languages: 1, isOn: false)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AppString("翻译"))
            .accessibilityHint(translation.sourceName.map { AppString("原文是\($0)") } ?? "")
        case .translating:
            ProgressView()
                .controlSize(.mini)
                .frame(minHeight: 30)
                .accessibilityLabel(AppString("翻译中…"))
        }
    }

    /// Accented while the translation is what's on screen.
    private func mark(languages: Int, isOn: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "translate")
                .font(.system(size: 13, weight: .semibold))
            Text(verbatim: "\(languages)")
                .font(Theme.body(12, weight: .semibold))
                .monospacedDigit()
        }
        .foregroundStyle(isOn ? Theme.accent : Theme.textFaint)
        .padding(.trailing, 12)
        .frame(minHeight: 30)
        .contentShape(Rectangle())
    }

    private func sourceText(showingOriginal: Bool) -> String {
        guard let name = translation.sourceName else {
            return showingOriginal ? AppString("原文") : AppString("机器翻译")
        }
        return showingOriginal ? AppString("原文（\(name)）") : AppString("译自\(name)")
    }
}
