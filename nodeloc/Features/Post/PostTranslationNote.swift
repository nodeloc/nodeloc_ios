//
//  PostTranslationNote.swift
//  nodeloc
//
//  The line under a post's body about its language (mobile-api.md 帖子翻译),
//  as the web's note under the body: 「译自简体中文 · 查看原文」 on a
//  translation, which switches that post (and, on the first post, the title)
//  to the original and back; 「翻译」 on a post in another language that
//  has no stored translation, for a signed-in reader.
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
                HStack(spacing: 5) {
                    Image(systemName: "translate")
                        .font(.system(size: 11, weight: .semibold))
                    Text(sourceText(showingOriginal: showingOriginal))
                        .foregroundStyle(Theme.textFaint)
                    Text("·").foregroundStyle(Theme.textFaint)
                    Text(showingOriginal ? AppString("显示译文") : AppString("显示原文"))
                        .fontWeight(.semibold)
                }
                .font(Theme.body(12))
                .foregroundStyle(Theme.accent)
                .lineLimit(1)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(showingOriginal ? AppString("显示译文") : AppString("显示原文"))
            .accessibilityHint(sourceText(showingOriginal: showingOriginal))
        case .offer:
            Button(action: onTranslate) {
                Label(AppString("翻译"), systemImage: "translate")
                    .font(Theme.body(12, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(translation.sourceName.map { AppString("原文是\($0)") } ?? "")
        case .translating:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(AppString("翻译中…"))
            }
            .font(Theme.body(12))
            .foregroundStyle(Theme.textFaint)
            .padding(.vertical, 6)
        }
    }

    private func sourceText(showingOriginal: Bool) -> String {
        guard let name = translation.sourceName else {
            return showingOriginal ? AppString("原文") : AppString("机器翻译")
        }
        return showingOriginal ? AppString("原文（\(name)）") : AppString("译自\(name)")
    }
}
