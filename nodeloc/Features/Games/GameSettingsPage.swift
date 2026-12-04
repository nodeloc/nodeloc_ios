//
//  GameSettingsPage.swift
//  nodeloc
//
//  设置 › 小游戏 (docs/game-container-design.md §4.2, §9.3):
//
//  * 游戏能量 — balance and what today's limits have left;
//  * 自我限制 — the reader's own daily caps and pausing staked tables.
//    Lower takes effect at once, higher after 24 hours, a pause can't be
//    shortened; the server enforces all of it, this page only says so;
//  * 游戏缓存 — installed packages, one by one or all at once.
//

import SwiftUI

@MainActor
@Observable
final class GameSettingsStore {
    private let client = DiscourseClient()
    private(set) var wallet: GameWallet?
    private(set) var isLoading = false
    private(set) var isSaving = false
    var error: String?
    private(set) var loadFailed = false
    /// Bumped to re-read the package cache after a removal.
    private(set) var cacheVersion = 0

    func load() async {
        guard DiscourseAuth.shared.isAuthenticated, FeatureFlags.shared.miniGamesEnabled else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            wallet = try await client.gameWallet()
            loadFailed = false
        } catch {
            // Shown in place; an alert for a page that just opened is noise.
            loadFailed = true
        }
    }

    func save(_ input: GameSelfLimitInput) async {
        isSaving = true
        defer { isSaving = false }
        do {
            wallet = try await client.setGameSelfLimits(input)
            ToastCenter.shared.show(AppString("已保存"))
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? AppString("保存失败")
        }
    }

    func removePackage(_ slug: String) {
        GamePackageManager.shared.remove(slug)
        cacheVersion += 1
    }

    func removeAllPackages() {
        GamePackageManager.shared.removeAll()
        cacheVersion += 1
    }
}

/// A cap choice; nil is the platform default.
private struct CapOption: Identifiable, Equatable {
    let value: Int?
    var id: Int { value ?? -1 }
}

struct GameSettingsPage: View {
    let onClose: () -> Void
    @State private var store = GameSettingsStore()
    @State private var pauseDays: Int?
    @State private var confirmClearAll = false
    @State private var showsHistory = false

    private var signedIn: Bool { DiscourseAuth.shared.isAuthenticated && FeatureFlags.shared.miniGamesEnabled }

    var body: some View {
        VStack(spacing: 0) {
            SettingsBar(title: AppString("小游戏"), onClose: onClose) {
                if store.isLoading || store.isSaving { ProgressView().controlSize(.small) }
            }
            Form {
                if signedIn {
                    walletSection
                    limitsSection
                }
                cacheSection
            }
            .scrollIndicators(.hidden)
        }
        .background(Theme.bg.ignoresSafeArea())
        .task { await store.load() }
        .sheet(isPresented: $showsHistory) { GameEnergyHistorySheet() }
        .alert(
            AppString("暂停下注场 \(pauseDays ?? 0) 天？"),
            isPresented: Binding(get: { pauseDays != nil }, set: { if !$0 { pauseDays = nil } })
        ) {
            Button(AppString("暂停"), role: .destructive) {
                let days = pauseDays ?? 0
                pauseDays = nil
                Task { await store.save(currentInput(pauseDays: days)) }
            }
            Button(AppString("取消"), role: .cancel) { pauseDays = nil }
        } message: {
            Text(AppString("暂停期间只能进练习场，到期前不能提前取消。"))
        }
        .alert(AppString("清除全部游戏缓存？"), isPresented: $confirmClearAll) {
            Button(AppString("清除"), role: .destructive) { store.removeAllPackages() }
            Button(AppString("取消"), role: .cancel) {}
        } message: {
            Text(AppString("下次打开游戏时会重新下载。正在运行的游戏不受影响。"))
        }
        .alert(
            AppString("出错了"),
            isPresented: Binding(get: { store.error != nil }, set: { if !$0 { store.error = nil } })
        ) {
            Button(AppString("好"), role: .cancel) { store.error = nil }
        } message: {
            Text(store.error ?? "")
        }
    }

    // MARK: Wallet

    @ViewBuilder
    private var walletSection: some View {
        SettingsSection(
            title: AppString("游戏能量"),
            footer: AppString("游戏能量不能转给他人；兑入的和与真人对局赢的可以在游戏里兑回社区能量。每日额度按北京时间 0 点重置。")
        ) {
            if let wallet = store.wallet {
                LabeledContent(AppString("余额"), value: String(wallet.balance))
                if let withdrawable = wallet.withdrawable {
                    LabeledContent(AppString("可兑回"), value: String(withdrawable))
                }
                LabeledContent(AppString("今日下注"), value: "\(wallet.limits.stakeToday) / \(wallet.limits.stakeCap)")
                LabeledContent(AppString("今日净输"), value: "\(wallet.limits.netLossToday) / \(wallet.limits.netLossCap)")
                LabeledContent(AppString("今日兑入"), value: "\(wallet.limits.depositToday) / \(wallet.limits.depositCap)")
                if wallet.limits.withdrawEnabled == true, let cap = wallet.limits.withdrawCap {
                    LabeledContent(AppString("今日兑回"), value: "\(wallet.limits.withdrawToday ?? 0) / \(cap)")
                }
                Button(AppString("游戏能量明细")) { showsHistory = true }
            } else {
                Text(store.isLoading ? AppString("正在加载…") : store.loadFailed ? AppString("暂时读不到游戏能量") : AppString("暂无数据"))
                    .foregroundStyle(Theme.textMuted)
            }
        }
    }

    // MARK: Self-limits

    @ViewBuilder
    private var limitsSection: some View {
        let limits = store.wallet?.selfLimits
        SettingsSection(title: AppString("自我限制"), footer: limitsFooter) {
            SettingsPickerRow(
                title: AppString("每日下注上限"),
                options: stakeOptions,
                label: { label($0, cap: platformStakeCap) },
                selection: Binding(
                    get: { CapOption(value: limits?.stakeCap) },
                    set: { option in Task { await store.save(currentInput(stakeCap: .some(option.value))) } }
                )
            )
            SettingsPickerRow(
                title: AppString("每日净输上限"),
                options: lossOptions,
                label: { label($0, cap: platformLossCap) },
                selection: Binding(
                    get: { CapOption(value: limits?.netLossCap) },
                    set: { option in Task { await store.save(currentInput(netLossCap: .some(option.value))) } }
                )
            )
            if let paused = store.wallet?.pausedUntilDate, paused > .now {
                LabeledContent(AppString("下注场已暂停至"), value: paused.formatted(date: .abbreviated, time: .shortened))
            } else {
                Menu {
                    ForEach([1, 7, 30], id: \.self) { days in
                        Button(AppString("\(days) 天")) { pauseDays = days }
                    }
                } label: {
                    Label(AppString("暂停下注场"), systemImage: "pause.circle")
                }
            }
        }
        .disabled(store.wallet == nil || store.isSaving)
    }

    private var platformStakeCap: Int { store.wallet?.platformCaps?.stakeCap ?? 5_000 }
    private var platformLossCap: Int { store.wallet?.platformCaps?.netLossCap ?? 1_000 }

    private var stakeOptions: [CapOption] {
        [CapOption(value: nil)] + [2_000, 1_000, 500, 200, 100].filter { $0 < platformStakeCap }.map { CapOption(value: $0) }
    }

    private var lossOptions: [CapOption] {
        [CapOption(value: nil)] + [500, 200, 100, 50].filter { $0 < platformLossCap }.map { CapOption(value: $0) }
    }

    private func label(_ option: CapOption, cap: Int) -> String {
        option.value.map(String.init) ?? AppString("不自设（\(cap)）")
    }

    private var limitsFooter: String {
        var lines = [AppString("调低立即生效；调高或取消要 24 小时后生效。")]
        if let limits = store.wallet?.selfLimits, let at = GameWallet.date(limits.pendingRaiseAt) {
            lines.append(AppString("待生效的调整：\(at.formatted(date: .abbreviated, time: .shortened)) 起。"))
        }
        return lines.joined(separator: "\n")
    }

    /// The change on top of what is set now — the endpoint takes the whole
    /// set every time.
    private func currentInput(stakeCap: Int?? = nil, netLossCap: Int?? = nil, pauseDays: Int = 0) -> GameSelfLimitInput {
        let limits = store.wallet?.selfLimits
        return GameSelfLimitInput(
            stakeCap: stakeCap ?? limits?.pendingStakeCap ?? limits?.stakeCap,
            netLossCap: netLossCap ?? limits?.pendingNetLossCap ?? limits?.netLossCap,
            pauseDays: pauseDays
        )
    }

    // MARK: Cache

    @ViewBuilder
    private var cacheSection: some View {
        let _ = store.cacheVersion
        let manager = GamePackageManager.shared
        let installed = manager.installed
        let names = Dictionary(RecentAppsStore.shared.items.map { ($0.slug, $0.name) }, uniquingKeysWith: { first, _ in first })
        SettingsSection(
            title: AppString("游戏缓存"),
            footer: AppString("共 \(Self.size(manager.totalBytes))。最多保留 300MB，最近 7 天玩过的游戏不会被自动清理。")
        ) {
            if installed.isEmpty {
                Text(AppString("没有已下载的游戏"))
                    .foregroundStyle(Theme.textMuted)
            }
            ForEach(installed, id: \.slug) { item in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(names[item.slug] ?? item.slug)
                        Text(AppString("版本 \(item.record.version ?? String(item.record.build)) · \(Self.size(item.record.bytes + (item.record.pendingBytes ?? 0)))"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if manager.running.contains(item.slug) {
                        Text(AppString("运行中")).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .swipeActions {
                    if !manager.running.contains(item.slug) {
                        Button(AppString("删除"), role: .destructive) { store.removePackage(item.slug) }
                    }
                }
            }
            if !installed.isEmpty {
                SettingsNavRow(title: AppString("清除全部游戏缓存"), icon: "trash", isDestructive: true) {
                    confirmClearAll = true
                }
            }
        }
    }

    private static func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
