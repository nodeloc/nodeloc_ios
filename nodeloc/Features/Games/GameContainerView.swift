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
            GameDepositSheet(prompt: prompt) { session.finishDeposit($0) }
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
        _ = await GameShareModule.present(items: [session.app.name, link], from: presenter)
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
                    LabeledContent(AppString("游戏"), value: gameName)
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

/// §9.4: community energy into the game wallet, one way. The amount is picked
/// here; the game can only open the sheet.
struct GameDepositSheet: View {
    let prompt: GameDepositPrompt
    let onFinish: (Int?) -> Void
    @State private var amount: Int

    init(prompt: GameDepositPrompt, onFinish: @escaping (Int?) -> Void) {
        self.prompt = prompt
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
                        Text(AppString("社区能量按 1:1 兑入游戏能量。游戏能量只能在游戏中使用，不能兑回社区能量，也不能转给他人。"))
                    }
                } else {
                    Section {
                        Text(prompt.remainingToday <= 0
                             ? AppString("今天的兑入额度已用完。")
                             : AppString("社区能量不足。"))
                            .foregroundStyle(Theme.textMuted)
                    }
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
