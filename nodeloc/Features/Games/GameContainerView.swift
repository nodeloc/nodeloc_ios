//
//  GameContainerView.swift
//  nodeloc
//
//  What the game's controller shows (docs/game-container-design.md §5.1):
//  the web view edge to edge, a native loading screen over it until
//  `nl.ready()`, the shared capsule, and the native sheets the game can ask
//  for but never draw — exit confirmation, payment, deposit.
//

import SwiftUI

struct GameContainerView: View {
    @Bindable var session: GameSession

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topTrailing) {
                session.background.ignoresSafeArea()

                if let webView = session.webView {
                    GameWebViewHost(webView: webView)
                        .ignoresSafeArea()
                        .opacity(session.showsLoadingScreen ? 0 : 1)
                }

                if session.showsLoadingScreen {
                    GameLoadingView(session: session)
                        .ignoresSafeArea()
                        .transition(.opacity)
                }

                capsule
                    .padding(.trailing, max(proxy.safeAreaInsets.trailing, 12))
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { session.capsuleRect = $0 }

                if let toast = session.toast {
                    Text(toast)
                        .font(Theme.body(14, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.black.opacity(0.75), in: Capsule())
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .allowsHitTesting(false)
                        .transition(.opacity.combined(with: .scale(scale: 0.95)))
                }
            }
            .onAppear { session.safeArea = Self.insets(proxy) }
            .onChange(of: proxy.size) { session.safeArea = Self.insets(proxy) }
        }
        .animation(.easeOut(duration: 0.25), value: session.showsLoadingScreen)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .alert(AppString("退出游戏？"), isPresented: $session.isConfirmingExit) {
            Button(AppString("继续游戏"), role: .cancel) {}
            Button(AppString("退出"), role: .destructive) { session.close() }
        } message: {
            Text(session.exitGuardMessage ?? AppString("退出将由系统托管出牌"))
        }
        .alert(
            AppString("用浏览器打开链接？"),
            isPresented: Binding(get: { session.externalLink != nil }, set: { if !$0 { session.externalLink = nil } })
        ) {
            Button(AppString("取消"), role: .cancel) { session.externalLink = nil }
            Button(AppString("打开")) {
                if let url = session.externalLink { UIApplication.shared.open(url) }
                session.externalLink = nil
            }
        } message: {
            Text(session.externalLink?.absoluteString ?? "")
        }
        .sheet(item: $session.paymentPrompt, onDismiss: { session.finishPayment(false) }) { prompt in
            GamePaymentSheet(gameName: session.app.name, prompt: prompt) { session.finishPayment($0) }
        }
        .sheet(item: $session.depositPrompt, onDismiss: { session.finishDeposit(nil) }) { prompt in
            GameDepositSheet(prompt: prompt, slug: session.slug) { session.finishDeposit($0) }
        }
        .sheet(item: $session.withdrawPrompt, onDismiss: { session.finishWithdraw(nil) }) { prompt in
            GameWithdrawSheet(prompt: prompt) { session.finishWithdraw($0) }
        }
        .sheet(item: $session.stakePrompt, onDismiss: { session.finishStake(nil) }) { prompt in
            GameStakeSheet(gameName: session.app.name, prompt: prompt) { session.finishStake($0) }
        }
        .sheet(item: $session.chatShare, onDismiss: { session.finishChatShare() }) { share in
            ChatUserPickerSheet(title: AppString("发给…"), confirmLabel: AppString("发送")) { usernames in
                await session.sendChatShare(share, to: usernames)
            }
        }
        .confirmationDialog(
            AppString("分享到"),
            isPresented: Binding(get: { session.shareChoiceOpen }, set: { if !$0 { session.finishShareChoice(nil) } }),
            titleVisibility: .visible
        ) {
            Button(AppString("站内聊天")) { session.finishShareChoice(.chat) }
            Button(AppString("更多分享方式")) { session.finishShareChoice(.system) }
            Button(AppString("取消"), role: .cancel) { session.finishShareChoice(nil) }
        }
        .alert(
            AppString("请先登录后再玩游戏"),
            isPresented: Binding(get: { session.showsSignInPrompt }, set: { if !$0 { session.showsSignInPrompt = false } })
        ) {
            Button(AppString("取消"), role: .cancel) { session.finishSignIn() }
            Button(AppString("去登录")) { session.startSignIn() }
        } message: {
            Text(AppString("登录 NodeLoc 账号后就能匹配对局、开好友房。"))
        }
        .fullScreenCover(isPresented: $session.showsSignIn, onDismiss: { session.finishSignIn() }) {
            AuthFlowOverlay(onDismiss: { session.showsSignIn = false })
                .environment(session.appState ?? AppState())
        }
        .alert(AppString("休息一下吧"), isPresented: $session.showsPlayReminder) {
            Button(AppString("继续游戏"), role: .cancel) {}
            Button(AppString("退出游戏")) { session.requestExit() }
        } message: {
            Text(AppString("你已经连续玩了 60 分钟。"))
        }
        .sheet(isPresented: $session.showsAbout) {
            AppAboutSheet(app: session.app, installID: nil)
        }
        .sheet(isPresented: $session.showsFlag) {
            if let topicID = session.app.hostTopic?.id {
                FlagSheet(target: FlagTarget(kind: .topic, id: topicID, authorUsername: session.app.author?.username))
            }
        }
    }

    private static func insets(_ proxy: GeometryProxy) -> UIEdgeInsets {
        let insets = proxy.safeAreaInsets
        return UIEdgeInsets(top: insets.top, left: insets.leading, bottom: insets.bottom, right: insets.trailing)
    }

    /// §5.1 更多: about, share, report, block, mute, clear data, exit.
    private var capsule: some View {
        CapsuleControls(
            isLoading: false,
            topInset: max(session.safeArea.top, 8),
            onClose: { session.requestExit() }
        ) {
            Button { session.showsAbout = true } label: {
                Label(AppString("关于"), systemImage: "info.circle")
            }
            Button {
                Task { await shareGame() }
            } label: {
                Label(AppString("分享"), systemImage: "square.and.arrow.up")
            }
            Button { session.setMuted(!session.isMuted) } label: {
                if session.isMuted {
                    Label(AppString("取消静音"), systemImage: "speaker.wave.2")
                } else {
                    Label(AppString("静音"), systemImage: "speaker.slash")
                }
            }
            if session.app.hostTopic?.id != nil {
                Button { session.showsFlag = true } label: {
                    Label(AppString("举报"), systemImage: "flag")
                }
            }
            if let author = session.app.author?.username {
                Button(role: .destructive) {
                    Task {
                        await BlockedUsersStore.shared.blockAndConfirm(username: author, reportingPostID: nil)
                        session.close()
                    }
                } label: {
                    Label(AppString("屏蔽作者"), systemImage: "hand.raised")
                }
            }
            #if DEBUG
            Button { session.debugTriggerPlayReminder() } label: {
                Label("DEBUG 休息提醒", systemImage: "timer")
            }
            #endif
            Button(role: .destructive) {
                Task { await session.clearData() }
            } label: {
                Label(AppString("清除本游戏数据"), systemImage: "trash")
            }
            Button(role: .destructive) { session.requestExit() } label: {
                Label(AppString("退出游戏"), systemImage: "xmark.circle")
            }
        }
    }

    private func shareGame() async {
        guard let presenter = session.presenter else { return }
        let link = GameShareModule.inviteURL(slug: session.slug, roomCode: nil)
        // After the menu has closed, so the choice dialog has somewhere to go.
        try? await Task.sleep(for: .milliseconds(300))
        _ = await GameShareModule.share(
            session: session, text: session.app.name, link: link,
            items: [session.app.name, link], from: presenter
        )
    }
}

// MARK: - Loading

/// Drawn natively so it shows at once, before any of the game has loaded:
/// logo, name, progress; on failure 重试 / 退出.
private struct GameLoadingView: View {
    let session: GameSession

    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            AppLogo(app: session.app, size: 84, cornerRadius: 22)
                .shadow(color: .black.opacity(0.25), radius: 12, y: 6)
            Text(session.app.name)
                .font(Theme.body(18, weight: .bold))
                .foregroundStyle(.white)

            switch session.phase {
            case .failed(let message):
                VStack(spacing: 14) {
                    Text(message)
                        .font(Theme.body(14))
                        .foregroundStyle(.white.opacity(0.85))
                        .multilineTextAlignment(.center)
                    HStack(spacing: 12) {
                        Button(AppString("退出")) { session.close() }
                            .buttonStyle(GameLoadingButtonStyle(filled: false))
                        Button(AppString("重试")) { session.retry() }
                            .buttonStyle(GameLoadingButtonStyle(filled: true))
                    }
                }
                .padding(.horizontal, 32)
            default:
                VStack(spacing: 8) {
                    ProgressView(value: fraction)
                        .progressViewStyle(.linear)
                        .tint(.white)
                        .frame(width: 200)
                    Text(status)
                        .font(Theme.body(12))
                        .foregroundStyle(.white.opacity(0.7))
                        .monospacedDigit()
                }
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(session.background)
    }

    private var fraction: Double {
        switch session.phase {
        case .preparing(.downloading(let value)): return value
        case .preparing: return 0
        default: return session.loadingProgress
        }
    }

    private var status: String {
        switch session.phase {
        case .preparing(.checking): return AppString("正在检查更新…")
        case .preparing(.downloading(let value)): return AppString("正在下载 \(Int(value * 100))%")
        case .preparing(.verifying): return AppString("正在校验…")
        default: return AppString("正在加载 \(Int(session.loadingProgress * 100))%")
        }
    }
}

private struct GameLoadingButtonStyle: ButtonStyle {
    let filled: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.body(15, weight: .semibold))
            .foregroundStyle(filled ? .black : .white)
            .frame(width: 110, height: 40)
            .background(filled ? Color.white : Color.white.opacity(0.15), in: Capsule())
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

// MARK: - Energy sheets

/// §6.4: drawn by the app over the game, so the game can't fake or hide it.
/// Shows the game, what for, how much, and the balance it comes out of.
struct GamePaymentSheet: View {
    let gameName: String
    let prompt: GamePaymentPrompt
    let onFinish: (Bool) -> Void

    private var insufficient: Bool { (prompt.balance ?? .max) < prompt.order.amount }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent(AppString("游戏名称"), value: gameName)
                    LabeledContent(AppString("用途"), value: prompt.order.title ?? kindLabel)
                    LabeledContent(AppString("金额")) {
                        Text(AppString("\(prompt.order.amount) 游戏能量")).fontWeight(.semibold)
                    }
                    if let balance = prompt.balance {
                        LabeledContent(AppString("当前余额"), value: AppString("\(balance) 游戏能量"))
                    }
                } footer: {
                    Text(insufficient
                         ? AppString("游戏能量不足。")
                         : AppString("游戏能量只能在游戏中使用，不能转给他人。"))
                }
            }
            .navigationTitle(AppString("确认支付"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppString("取消")) { onFinish(false) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppString("确认支付")) { onFinish(true) }
                        .disabled(insufficient)
                }
            }
        }
        .presentationDetents([.medium])
        .interactiveDismissDisabled(false)
    }

    private var kindLabel: String {
        switch prompt.order.kind {
        case "ticket": return AppString("门票")
        case "item": return AppString("道具")
        case "stake": return AppString("底注")
        default: return prompt.order.kind
        }
    }
}

/// §9.4 下注场入座确认: the base stake, the most one hand can lose, and what is
/// left of today's limits. "Don't ask again" holds for this base stake until
/// the game is closed.
struct GameStakeSheet: View {
    let gameName: String
    let prompt: GameStakePrompt
    let onFinish: (Bool?) -> Void
    @State private var remember = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent(AppString("游戏名称"), value: gameName)
                    if let title = prompt.title {
                        LabeledContent(AppString("牌桌"), value: title)
                    }
                    LabeledContent(AppString("底注")) {
                        Text(AppString("\(prompt.base) 游戏能量")).fontWeight(.semibold)
                    }
                    LabeledContent(AppString("单局最多输"), value: AppString("\(prompt.cap) 游戏能量"))
                    if let wallet = prompt.wallet {
                        LabeledContent(AppString("当前余额"), value: AppString("\(wallet.balance) 游戏能量"))
                    }
                }
                if prompt.wallet != nil {
                    Section(AppString("今日剩余额度")) {
                        if let stake = prompt.remainingStake {
                            LabeledContent(AppString("还可下注"), value: String(stake))
                        }
                        if let loss = prompt.remainingLoss {
                            LabeledContent(AppString("还可净输"), value: String(loss))
                        }
                    }
                }
                Section {
                    Toggle(AppString("本次游戏同一底注不再确认"), isOn: $remember)
                } footer: {
                    Text(footer)
                }
            }
            .navigationTitle(AppString("确认入座"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppString("取消")) { onFinish(nil) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppString("入座")) { onFinish(remember) }
                        .disabled(prompt.blocked)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var footer: String {
        if prompt.wallet?.isPaused == true {
            return AppString("你已暂停下注场，期间只能进练习场。")
        }
        if prompt.isOverLimits {
            return AppString("今天的额度不够这张牌桌，可以去练习场。")
        }
        if prompt.isShortOfBalance {
            return AppString("入座会先冻结单局最多可能输的游戏能量，你的余额不够。可以领取免费游戏能量或去练习场。")
        }
        return AppString("输赢按底注和倍数结算，单局封顶。游戏能量只能在游戏中使用，不能转给他人。")
    }
}

/// §9.4: community energy into the game wallet. The amount is picked here;
/// the game can only open the sheet.
struct GameDepositSheet: View {
    let prompt: GameDepositPrompt
    /// The game, for the history link.
    var slug: String?
    let onFinish: (Int?) -> Void
    @State private var amount: Int

    init(prompt: GameDepositPrompt, slug: String? = nil, onFinish: @escaping (Int?) -> Void) {
        self.prompt = prompt
        self.slug = slug
        self.onFinish = onFinish
        _amount = State(initialValue: min(100, prompt.maximum))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent(AppString("社区能量"), value: String(prompt.communityBalance))
                    LabeledContent(AppString("游戏能量"), value: String(prompt.walletBalance))
                    LabeledContent(AppString("今日还可兑入"), value: String(max(0, prompt.remainingToday)))
                }
                if prompt.maximum > 0 {
                    Section {
                        Stepper(value: $amount, in: 1...prompt.maximum, step: stepSize) {
                            Text(AppString("兑入 \(amount)")).monospacedDigit()
                        }
                    } footer: {
                        Text(AppString("社区能量按 1:1 兑入游戏能量。游戏能量不能转给他人；兑入的和与真人对局赢的可以兑回社区能量。"))
                    }
                } else {
                    Section {
                        Text(prompt.remainingToday <= 0
                             ? AppString("今天的兑入额度已用完。")
                             : AppString("社区能量不足。"))
                            .foregroundStyle(Theme.textMuted)
                    }
                }
                Section {
                    NavigationLink(AppString("游戏能量明细")) { GameEnergyHistoryView(game: slug) }
                }
            }
            .navigationTitle(AppString("兑入游戏能量"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppString("取消")) { onFinish(nil) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppString("确认")) { onFinish(amount) }
                        .disabled(prompt.maximum <= 0 || amount <= 0)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var stepSize: Int { prompt.maximum >= 100 ? 10 : 1 }
}

/// 兑回: withdrawable game energy back to community energy, 1:1. The amount is
/// picked here; the game can only open the sheet.
struct GameWithdrawSheet: View {
    let prompt: GameWithdrawPrompt
    let onFinish: (Int?) -> Void
    @State private var amount: Int

    init(prompt: GameWithdrawPrompt, onFinish: @escaping (Int?) -> Void) {
        self.prompt = prompt
        self.onFinish = onFinish
        _amount = State(initialValue: min(max(prompt.minimum, min(100, prompt.maximum)), prompt.maximum))
    }

    private var canWithdraw: Bool { prompt.maximum >= prompt.minimum }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent(AppString("游戏能量"), value: String(prompt.walletBalance))
                    LabeledContent(AppString("可兑回"), value: String(prompt.withdrawable))
                    LabeledContent(AppString("今日还可兑回"), value: String(max(0, prompt.remainingToday)))
                }
                if canWithdraw {
                    Section {
                        Stepper(value: $amount, in: prompt.minimum...prompt.maximum, step: stepSize) {
                            Text(AppString("兑回 \(amount)")).monospacedDigit()
                        }
                    } footer: {
                        Text(footer)
                    }
                } else {
                    Section {
                        Text(reason)
                            .foregroundStyle(Theme.textMuted)
                    } footer: {
                        Text(AppString("兑入的和与真人对局赢的游戏能量可以兑回；每日免费领取的和从机器人那里赢的只能在游戏里用。"))
                    }
                }
                Section {
                    NavigationLink(AppString("游戏能量明细")) { GameEnergyHistoryView(game: prompt.slug) }
                }
            }
            .navigationTitle(AppString("兑回社区能量"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppString("取消")) { onFinish(nil) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppString("确认兑回")) { onFinish(amount) }
                        .disabled(!canWithdraw || amount < prompt.minimum)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var footer: String {
        var text = AppString("游戏能量按 1:1 兑回社区能量。")
        if prompt.lockDays > 0 {
            text += AppString("兑回的社区能量 \(prompt.lockDays) 天内不能转给他人（转账、打赏、红包）。")
        }
        return text
    }

    private var reason: String {
        if prompt.remainingToday <= 0 { return AppString("今天的兑回额度已用完。") }
        if prompt.withdrawable < prompt.minimum { return AppString("可兑回的游戏能量不足 \(prompt.minimum)。") }
        return AppString("今天还能兑回的不足 \(prompt.minimum)。")
    }

    private var stepSize: Int { prompt.maximum >= 100 ? 10 : 1 }
}
