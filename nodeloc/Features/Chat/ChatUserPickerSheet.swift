//
//  ChatUserPickerSheet.swift
//  nodeloc
//
//  Picks people: for starting a group chat, and for adding to an existing one.
//

import SwiftUI

/// Search-and-select over site users.
///
/// One sheet for two jobs — starting a chat (`POST /api/v1/chat/groups` when
/// several are picked) and adding to a group (`POST
/// /api/v1/chat/groups/{id}/members`): both callers need a set of usernames.
///
/// A group chat only takes the reader's friends: people who follow them, or
/// whose direct chat with them has messages from both sides. The sheet asks
/// the server who qualifies and says so before the request is refused.
struct ChatUserPickerSheet: View {
    /// When the friends-only rule applies to what is picked.
    enum FriendRule {
        /// Adding to a group: everyone picked has to be a friend.
        case always
        /// Starting a chat: one person is a direct message and anyone will
        /// do; two or more make a group.
        case whenSeveral
    }

    let title: String
    let confirmLabel: String
    var friendRule: FriendRule = .whenSeveral
    /// Where to put the group's name, for a caller that starts one: asked for
    /// once enough people are picked to make a group.
    var groupName: Binding<String>?
    /// How many may be picked. The server has the last word.
    var maxSelection = 10
    /// Returns whether it succeeded; a failure keeps the sheet open with the
    /// selection intact.
    let onConfirm: ([String]) async -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""
    @State private var results: [DiscourseUser] = []
    @State private var selected: [DiscourseUser] = []
    @State private var isSearching = false
    @State private var isSubmitting = false
    @State private var searchTask: Task<Void, Never>?
    /// Lowercased username → whether they may be pulled into a group. Absent
    /// until the server has answered; an older server never answers, and
    /// then nobody is marked.
    @State private var friendship: [String: Bool] = [:]

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                searchField

                Text(friendRule == .always
                     ? AppString("群聊只能拉关注了你、或和你私信聊过的人")
                     : AppString("选一个人是私信，选多个人是群聊（只能拉关注了你、或和你私信聊过的人）"))
                    .font(Theme.body(12))
                    .foregroundStyle(Theme.textMuted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 12)

                if !selected.isEmpty {
                    selectedStrip
                }

                if let groupName, selected.count > 1 {
                    TextField(AppString("群名称（可不填）"), text: groupName)
                        .font(Theme.body(15))
                        .padding(.horizontal, 14)
                        .frame(height: 40)
                        .background(Theme.surface, in: Capsule())
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                        .onChange(of: groupName.wrappedValue) { _, name in
                            if name.count > 30 { groupName.wrappedValue = String(name.prefix(30)) }
                        }
                }

                if !blockedNames.isEmpty {
                    Text(AppString("群聊只能拉好友：\(blockedNames.joined(separator: "、")) 没有关注你，也没和你私信聊过。"))
                        .font(Theme.body(13))
                        .foregroundStyle(Theme.danger)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 12)
                }

                resultList
            }
            .background(Theme.bg)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(confirmLabel) { submit() }
                        .disabled(selected.isEmpty || isSubmitting || !blockedNames.isEmpty)
                }
            }
            .disabled(isSubmitting)
        }
        .standardSheet([.medium, .large])
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.textFaint)
            TextField("搜索用户名", text: $searchText)
                .font(Theme.body(15))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .onChange(of: searchText) { _, term in search(term) }
            if isSearching {
                ProgressView().controlSize(.mini)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background(Theme.surface, in: Capsule())
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 10)
    }

    /// Known not to be a friend. Unknown counts as fine: the server has the
    /// last word.
    private func isStranger(_ user: DiscourseUser) -> Bool {
        friendship[user.username.lowercased()] == false
    }

    /// The picked people who stand in the way of a group.
    private var blockedNames: [String] {
        guard friendRule == .always || selected.count > 1 else { return [] }
        return selected.filter(isStranger).map(\.username)
    }

    private var selectedStrip: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(selected) { user in
                    Button {
                        selected.removeAll { $0.id == user.id }
                    } label: {
                        HStack(spacing: 5) {
                            Text(user.username)
                                .font(Theme.body(13, weight: .semibold))
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .bold))
                        }
                        .foregroundStyle(Theme.onAccent)
                        .padding(.horizontal, 10)
                        .frame(height: 30)
                        .background(Theme.accentFill, in: Capsule())
                    }
                    .buttonStyle(.pressable)
                }
            }
            .padding(.horizontal, 16)
        }
        .scrollIndicators(.hidden)
        .padding(.bottom, 12)
    }

    private var resultList: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(results) { user in
                    let isPicked = selected.contains { $0.id == user.id }
                    let stranger = isStranger(user)
                    // Adding to a group: a stranger can't be picked at all.
                    let barred = stranger && friendRule == .always
                    // Starting a chat: it only matters once picking them
                    // would make a group, so a lone direct message stays quiet.
                    let flagged = stranger && (friendRule == .always || selected.contains { $0.id != user.id })
                    Button {
                        if barred {
                            ToastCenter.shared.show(AppString("群聊只能拉关注了你、或和你私信聊过的人"))
                        } else {
                            toggle(user)
                        }
                    } label: {
                        HStack(spacing: 12) {
                            RemoteAvatar(
                                url: user.avatarTemplate.flatMap {
                                    DiscourseClient().avatarURL(template: $0, size: 96)
                                },
                                letter: String(user.username.prefix(1)).uppercased(),
                                variant: user.id,
                                size: 38
                            )

                            VStack(alignment: .leading, spacing: 2) {
                                Text(user.name?.isEmpty == false ? user.name! : user.username)
                                    .font(Theme.body(15, weight: .semibold))
                                    .foregroundStyle(Theme.text)
                                    .lineLimit(1)
                                Text(flagged ? AppString("没关注你，也没和你私信聊过") : "@\(user.username)")
                                    .font(Theme.body(12))
                                    .foregroundStyle(Theme.textMuted)
                                    .lineLimit(1)
                            }

                            Spacer(minLength: 0)

                            if !barred {
                                Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 18))
                                    .foregroundStyle(isPicked ? Theme.accent : Theme.textFaint)
                            }
                        }
                        .opacity(barred ? 0.45 : 1)
                        .padding(.horizontal, Theme.pagePadding)
                        .padding(.vertical, 11)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.pressable)
                }

                if results.isEmpty, !searchText.isEmpty, !isSearching {
                    Text("没有找到用户")
                        .font(Theme.body(13))
                        .foregroundStyle(Theme.textMuted)
                        .padding(.top, 30)
                }
            }
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
    }

    private func toggle(_ user: DiscourseUser) {
        if let index = selected.firstIndex(where: { $0.id == user.id }) {
            selected.remove(at: index)
        } else if selected.count < maxSelection {
            selected.append(user)
        } else {
            ToastCenter.shared.show(AppString("最多选择 \(maxSelection) 人"))
        }
    }

    /// Debounced: the user endpoint is a real request and this fires per
    /// keystroke otherwise.
    private func search(_ term: String) {
        searchTask?.cancel()
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            results = []
            return
        }
        isSearching = true
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled else { return }
            let found = (try? await DiscourseClient().searchUsers(term: trimmed))?.users ?? []
            guard !Task.isCancelled else { return }
            results = found
            isSearching = false
            await loadFriendship(for: found)
        }
    }

    /// Asks once per person who of `users` may be pulled into a group. A
    /// failure (an older server has no such endpoint) leaves them unmarked.
    private func loadFriendship(for users: [DiscourseUser]) async {
        let unknown = users.map(\.username).filter { friendship[$0.lowercased()] == nil }
        guard !unknown.isEmpty,
              let friends = try? await DiscourseClient().chatFriends(among: unknown) else { return }
        for name in unknown.prefix(50) {
            friendship[name.lowercased()] = friends.contains(name.lowercased())
        }
    }

    private func submit() {
        isSubmitting = true
        Task {
            if await onConfirm(selected.map(\.username)) { dismiss() }
            isSubmitting = false
        }
    }
}
