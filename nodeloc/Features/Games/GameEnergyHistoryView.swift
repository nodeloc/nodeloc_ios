//
//  GameEnergyHistoryView.swift
//  nodeloc
//
//  游戏能量明细: the game wallet's ledger, newest first, a page at a time
//  (`GET /api/v1/games/wallet/history`). Opened from the profile energy
//  card's game-energy line, 设置 › 小游戏 and the in-game deposit / withdraw
//  sheets. `game` narrows it to one game plus the wallet-wide entries
//  (deposits, withdrawals, free grants); nil shows every game.
//

import SwiftUI

@MainActor
@Observable
final class GameEnergyHistoryStore {
    private(set) var entries: [GameWalletHistory.Entry] = []
    private(set) var isLoading = false
    private(set) var failed = false
    private(set) var isDone = false
    private var cursor: String?
    private let game: String?
    private let load: (String?, String?) async throws -> GameWalletHistory

    init(game: String?, load: ((String?, String?) async throws -> GameWalletHistory)? = nil) {
        self.game = game
        self.load = load ?? { game, cursor in
            try await DiscourseClient().gameWalletHistory(game: game, cursor: cursor)
        }
    }

    func reload() async {
        entries = []
        cursor = nil
        isDone = false
        await loadMore()
    }

    func loadMore() async {
        guard !isLoading, !isDone else { return }
        isLoading = true
        failed = false
        defer { isLoading = false }
        do {
            let page = try await load(game, cursor)
            entries += page.entries
            cursor = page.nextCursor
            isDone = page.nextCursor == nil
        } catch {
            failed = true
        }
    }
}

struct GameEnergyHistoryView: View {
    @State private var store: GameEnergyHistoryStore

    init(game: String? = nil, load: ((String?, String?) async throws -> GameWalletHistory)? = nil) {
        _store = State(initialValue: GameEnergyHistoryStore(game: game, load: load))
    }

    var body: some View {
        List {
            ForEach(store.entries) { entry in
                row(entry)
                    .onAppear {
                        if entry.id == store.entries.last?.id { Task { await store.loadMore() } }
                    }
            }
            footer
                .listRowSeparator(.hidden)
        }
        .listStyle(.plain)
        .navigationTitle(AppString("游戏能量明细"))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await store.reload() }
        .task { if store.entries.isEmpty { await store.reload() } }
    }

    private func row(_ entry: GameWalletHistory.Entry) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.label)
                    .font(Theme.body(15, weight: .semibold))
                    .foregroundStyle(Theme.text)
                Text(subtitle(entry))
                    .font(Theme.body(12))
                    .foregroundStyle(Theme.textMuted)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 3) {
                Text(entry.amount > 0 ? "+\(entry.amount)" : String(entry.amount))
                    .font(Theme.body(16, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(entry.amount > 0 ? Theme.accent : Theme.text)
                Text(AppString("余额 \(entry.balanceAfter)"))
                    .font(Theme.body(12))
                    .monospacedDigit()
                    .foregroundStyle(Theme.textMuted)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    private func subtitle(_ entry: GameWalletHistory.Entry) -> String {
        var parts: [String] = []
        if let date = entry.date { parts.append(date.formatted(date: .abbreviated, time: .shortened)) }
        if let game = entry.game { parts.append(game.name) }
        if let after = entry.withdrawableAfter { parts.append(AppString("可兑回 \(after)")) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var footer: some View {
        HStack {
            Spacer()
            if store.isLoading {
                ProgressView().controlSize(.small)
            } else if store.failed {
                Button(AppString("加载失败，点此重试")) { Task { await store.loadMore() } }
                    .font(Theme.body(13))
            } else if store.entries.isEmpty {
                Text(AppString("还没有游戏能量变动"))
                    .font(Theme.body(13))
                    .foregroundStyle(Theme.textMuted)
            } else if store.isDone {
                Text(AppString("没有更多了"))
                    .font(Theme.body(12))
                    .foregroundStyle(Theme.textMuted)
            }
            Spacer()
        }
        .padding(.vertical, 8)
    }
}

/// The history in its own sheet, for places that have no navigation stack
/// (the profile energy card, 设置 › 小游戏).
struct GameEnergyHistorySheet: View {
    var game: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            GameEnergyHistoryView(game: game)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(AppString("关闭")) { dismiss() }
                    }
                }
        }
        .presentationDetents([.large])
    }
}
