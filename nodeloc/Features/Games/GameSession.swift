//
//  GameSession.swift
//  nodeloc
//
//  One run of one game: prepares the package, owns the web view, the bridge
//  and its modules, and the state the container draws — loading screen, exit
//  guard, native confirmation sheets, toasts
//  (docs/game-container-design.md §5.1).
//

import SwiftUI
import UIKit
import WebKit

@MainActor
@Observable
final class GameSession {
    enum Phase: Equatable {
        /// Getting the package ready (manifest, download, verification).
        case preparing(GamePreparePhase)
        /// The page is loading; ends at `nl.ready()` or the timeout.
        case loading
        case running
        case failed(String)
    }

    /// §5.1: the loading screen gives up after this long without `nl.ready()`.
    static let readyTimeout: Duration = .seconds(15)

    let app: DirectoryApp
    let backend: GameBackend
    var slug: String { app.slug }
    /// The room an invite link (`/games/{slug}?room=`) asked to join; the game
    /// reads it from `nl.system.getInfo().launch` and the entry URL's query.
    let launchRoom: String?
    /// Where the realtime service is (§8.4); nil leaves the game its default.
    private(set) var gameService: String?
    /// Extra `img-src` origins for avatars (`/games/config` → `image_origins`).
    private var imageOrigins: [String] = []

    /// The game on screen. There is only ever one.
    private(set) static weak var current: GameSession?

    /// An invite link for the game already open goes to it as an event
    /// instead of opening it again. True when it was handled here.
    static func deliverInvite(slug: String, room: String?) -> Bool {
        guard let session = current, !session.isClosed else { return false }
        guard session.slug == slug else {
            session.showToast(AppString("请先退出当前游戏"))
            return true
        }
        if let room { session.bridge?.dispatch("share.invite", data: ["room": room]) }
        return true
    }

    private(set) var phase: Phase = .preparing(.checking)
    private(set) var loadingProgress: Double = 0
    private(set) var package: GamePackage?
    private(set) var webView: WKWebView?
    private(set) var bridge: GameBridge?
    private(set) var orientation: String?

    // Exit guard (§5.1): while on, leaving asks first.
    private(set) var exitGuardOn = false
    private(set) var exitGuardMessage: String?
    var isConfirmingExit = false

    var toast: String?
    var externalLink: URL?
    var paymentPrompt: GamePaymentPrompt?
    var depositPrompt: GameDepositPrompt?
    var withdrawPrompt: GameWithdrawPrompt?
    var stakePrompt: GameStakePrompt?
    /// Base stakes the reader said not to confirm again this run.
    var rememberedStakes: Set<Int> = []
    /// §9.3 连续游戏提醒.
    var showsPlayReminder = false
    var showsAbout = false
    var showsFlag = false
    var isMuted = false

    /// Measured by the container, reported to the game.
    var capsuleRect: CGRect = .zero
    var safeArea: UIEdgeInsets = .zero
    var pixelRatio: CGFloat { presenter?.view.window?.screen.scale ?? presenter?.traitCollection.displayScale ?? 3 }

    /// The hosting controller, for share sheets and dismissal.
    weak var presenter: UIViewController?
    /// The app's state, for the sign-in flow shown over the game.
    weak var appState: AppState?

    /// 请先登录后再玩游戏 is up (the native prompt).
    var showsSignInPrompt = false
    /// The sign-in flow is up over the game.
    var showsSignIn = false
    private var signInContinuations: [CheckedContinuation<Bool, Never>] = []
    /// Asks the hosting controller to apply a new orientation.
    var onOrientationChange: ((String?) -> Void)?
    /// Dismisses the container.
    var onClose: (() -> Void)?

    private var schemeHandler: GameSchemeHandler?
    private var webDelegate: GameWebViewDelegate?
    private var audio: GameAudioModule?
    private var readyTimeout: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var paymentContinuation: CheckedContinuation<Bool, Never>?
    private var depositContinuation: CheckedContinuation<Int?, Never>?
    private var withdrawContinuation: CheckedContinuation<Int?, Never>?
    private var stakeContinuation: CheckedContinuation<Bool?, Never>?
    private var playClock: Task<Void, Never>?
    private var isClosed = false

    init(app: DirectoryApp, backend: GameBackend, launchRoom: String? = nil) {
        self.app = app
        self.backend = backend
        self.launchRoom = launchRoom
        self.orientation = GamePackageManager.shared.cachedOrientation(app.slug)
    }

    var background: Color {
        package?.manifest.background.flatMap(Color.init(cssHex:)) ?? Color(hex: 0x0B0F0E)
    }

    var showsLoadingScreen: Bool { phase != .running }

    // MARK: Start

    func start() {
        guard !isClosed else { return }
        Self.current = self
        GamePackageManager.shared.markRunning(slug, true)
        observeApp()
        startPlayClock()
        Task { await prepare() }
    }

    func retry() {
        if package != nil, webView != nil {
            loadEntry()
        } else {
            Task { await prepare() }
        }
    }

    /// Only `wss://`, plus plain `ws://` in debug builds to this machine (a
    /// gateway on the Mac the simulator runs on) or to the host of a plain-http
    /// local backend (a Mac on the LAN, for a debug build on a real phone).
    nonisolated static func acceptableService(_ raw: String?) -> String? {
        guard let raw, let url = URL(string: raw), let host = url.host, !host.isEmpty,
              !raw.contains(where: { $0 == ";" || $0 == "'" || $0 == "," || $0 == "*" || $0.isWhitespace })
        else { return nil }
        if url.scheme == "wss" { return raw }
        #if DEBUG
        if url.scheme == "ws" {
            if ["localhost", "127.0.0.1", "::1"].contains(host) { return raw }
            let site = DiscourseConfig.baseURL
            if site.scheme == "http", site.host == host { return raw }
        }
        #endif
        return nil
    }

    private func prepare() async {
        phase = .preparing(.checking)
        do {
            async let config = backend.gamesConfig()
            let prepared = try await GamePackageManager.shared.prepare(slug: slug, backend: backend) { [weak self] step in
                self?.phase = .preparing(step)
            }
            let fetched = await config
            gameService = Self.acceptableService(fetched?.gameService)
            imageOrigins = fetched?.imageOrigins ?? []
            guard !isClosed else { return }
            install(prepared)
        } catch let error as GamePackageError {
            phase = .failed(error.message)
        } catch {
            phase = .failed(GamePackageError.network.message)
        }
    }

    private func install(_ prepared: GamePackageManager.Prepared) {
        let package = prepared.package
        self.package = package
        orientation = package.manifest.orientation
        onOrientationChange?(orientation)

        // Declared ∩ approved (§3.2). Without a manifest response (offline
        // start) only what the package declares and the directory approved.
        let declared = Set(package.manifest.scopes ?? [])
        let approved = Set(prepared.release?.approvedScopes ?? app.approvedScopes ?? [])
        let bridge = GameBridge(gameID: package.gameID, grantedScopes: declared.intersection(approved))
        let audio = GameAudioModule(package: package)
        bridge.register(GameSystemModule(session: self))
        bridge.register(audio)
        bridge.register(GameHapticsModule())
        bridge.register(GameAuthModule(session: self))
        bridge.register(GameEnergyModule(session: self))
        bridge.register(GameShareModule(session: self))
        self.bridge = bridge
        self.audio = audio
        isMuted = audio.isMuted
        if bridge.isAllowed("audio.play") { audio.activate() }

        let handler = GameSchemeHandler(package: package, gameService: gameService, imageOrigins: imageOrigins)
        handler.onTamper = { [weak self] path in
            #if DEBUG
            print("[Game] \(path) does not match its signed hash")
            #endif
            self?.phase = .failed(GamePackageError.fileMismatch(path).message)
        }
        let delegate = GameWebViewDelegate(gameID: package.gameID)
        delegate.session = self
        schemeHandler = handler
        webDelegate = delegate
        #if DEBUG
        let inspectable = true
        #else
        let inspectable = false
        #endif
        webView = GameWebViewFactory.make(
            package: package, schemeHandler: handler, bridge: bridge, delegate: delegate, inspectable: inspectable
        )
        loadEntry()
    }

    private func loadEntry() {
        guard let webView, let package else { return }
        bridge?.resetModules()
        loadingProgress = 0
        phase = .loading
        var entry = package.entryURL
        if let launchRoom {
            entry.append(queryItems: [URLQueryItem(name: "room", value: launchRoom)])
        }
        webView.load(URLRequest(url: entry))
        readyTimeout?.cancel()
        readyTimeout = Task { [weak self] in
            try? await Task.sleep(for: Self.readyTimeout)
            guard !Task.isCancelled, let self, self.phase == .loading else { return }
            self.phase = .failed(AppString("加载失败"))
        }
    }

    // MARK: From the game

    func markReady() {
        readyTimeout?.cancel()
        loadingProgress = 1
        if phase == .loading || phase.isFailedLoad { phase = .running }
    }

    func setLoadingProgress(_ value: Double) {
        loadingProgress = min(max(value, 0), 1)
    }

    func setExitGuard(_ on: Bool, message: String?) {
        exitGuardOn = on
        exitGuardMessage = message.map { String($0.prefix(60)) }
    }

    func showToast(_ text: String) {
        toastTask?.cancel()
        withAnimation(.spring(duration: 0.3)) { toast = text }
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) { self?.toast = nil }
        }
    }

    func confirmExternalLink(_ url: URL) {
        guard externalLink == nil else { return }
        externalLink = url
    }

    func askPayment(_ prompt: GamePaymentPrompt) async throws -> Bool {
        guard paymentContinuation == nil, depositContinuation == nil, withdrawContinuation == nil, stakeContinuation == nil else {
            throw GameBridgeError(.rateLimited, "another confirmation is open")
        }
        return await withCheckedContinuation { continuation in
            paymentContinuation = continuation
            paymentPrompt = prompt
        }
    }

    /// Nil when declined; otherwise whether to skip asking again for this
    /// base stake.
    func askStake(_ prompt: GameStakePrompt) async throws -> Bool? {
        guard paymentContinuation == nil, depositContinuation == nil, withdrawContinuation == nil, stakeContinuation == nil else {
            throw GameBridgeError(.rateLimited, "another confirmation is open")
        }
        return await withCheckedContinuation { continuation in
            stakeContinuation = continuation
            stakePrompt = prompt
        }
    }

    func askDeposit(_ prompt: GameDepositPrompt) async throws -> Int? {
        guard paymentContinuation == nil, depositContinuation == nil, withdrawContinuation == nil, stakeContinuation == nil else {
            throw GameBridgeError(.rateLimited, "another confirmation is open")
        }
        return await withCheckedContinuation { continuation in
            depositContinuation = continuation
            depositPrompt = prompt
        }
    }

    func askWithdraw(_ prompt: GameWithdrawPrompt) async throws -> Int? {
        guard paymentContinuation == nil, depositContinuation == nil, withdrawContinuation == nil, stakeContinuation == nil else {
            throw GameBridgeError(.rateLimited, "another confirmation is open")
        }
        return await withCheckedContinuation { continuation in
            withdrawContinuation = continuation
            withdrawPrompt = prompt
        }
    }

    /// Called by the sheets — and by their dismissal, which counts as cancel.
    func finishPayment(_ confirmed: Bool) {
        paymentPrompt = nil
        paymentContinuation?.resume(returning: confirmed)
        paymentContinuation = nil
    }

    func finishDeposit(_ amount: Int?) {
        depositPrompt = nil
        depositContinuation?.resume(returning: amount)
        depositContinuation = nil
    }

    func finishWithdraw(_ amount: Int?) {
        withdrawPrompt = nil
        withdrawContinuation?.resume(returning: amount)
        withdrawContinuation = nil
    }

    func finishStake(_ result: Bool?) {
        stakePrompt = nil
        stakeContinuation?.resume(returning: result)
        stakeContinuation = nil
    }

    // MARK: Share

    enum ShareChannel { case chat, system }

    // MARK: Sign-in

    /// Asks the reader to sign in, without waiting: the token call that found
    /// no session has already failed with AUTH_REQUIRED.
    func offerSignIn() {
        Task { _ = await requestSignIn() }
    }

    /// 请先登录后再玩游戏 → the app's sign-in flow. True once signed in; the
    /// game is then reloaded so it starts over as that user.
    func requestSignIn() async -> Bool {
        if DiscourseAuth.shared.isAuthenticated { return true }
        guard !isClosed else { return false }
        return await withCheckedContinuation { continuation in
            signInContinuations.append(continuation)
            if !showsSignInPrompt && !showsSignIn { showsSignInPrompt = true }
        }
    }

    /// 去登录 on the prompt: the sign-in flow, after the alert has gone.
    func startSignIn() {
        showsSignInPrompt = false
        Task {
            try? await Task.sleep(for: .milliseconds(350))
            showsSignIn = true
        }
    }

    /// 取消 on the prompt, or the sign-in flow went away.
    func finishSignIn() {
        showsSignInPrompt = false
        showsSignIn = false
        let signedIn = DiscourseAuth.shared.isAuthenticated
        let waiting = signInContinuations
        signInContinuations = []
        waiting.forEach { $0.resume(returning: signedIn) }
        if signedIn, !isClosed { loadEntry() }
    }

    /// Non-nil while the 分享到… choice is up.
    var shareChoiceOpen = false
    var chatShare: GameChatShare?
    private var shareChoiceContinuation: CheckedContinuation<ShareChannel?, Never>?
    private var chatShareContinuation: CheckedContinuation<Bool, Never>?

    /// Chat needs a forum account; without one it's the system sheet.
    func askShareChannel() async -> ShareChannel? {
        guard DiscourseAuth.shared.isAuthenticated else { return .system }
        guard shareChoiceContinuation == nil, chatShareContinuation == nil else { return nil }
        return await withCheckedContinuation { continuation in
            shareChoiceContinuation = continuation
            shareChoiceOpen = true
        }
    }

    func finishShareChoice(_ channel: ShareChannel?) {
        shareChoiceOpen = false
        shareChoiceContinuation?.resume(returning: channel)
        shareChoiceContinuation = nil
    }

    func shareToChat(_ share: GameChatShare) async -> Bool {
        // Let the choice dialog finish going away first.
        try? await Task.sleep(for: .milliseconds(350))
        return await withCheckedContinuation { continuation in
            chatShareContinuation = continuation
            chatShare = share
        }
    }

    /// Sends the invite to the picked people: one person's direct chat, or a
    /// group chat for several, as 发起聊天 does.
    func sendChatShare(_ share: GameChatShare, to usernames: [String]) async -> Bool {
        do {
            let client = DiscourseClient()
            let channel = try await client.createDirectMessageChannel(usernames: usernames)
            _ = try await client.createChatMessage(channelID: channel.channel.id, message: "\(share.text)\n\(share.link.absoluteString)")
            showToast(AppString("已发送"))
            chatShareContinuation?.resume(returning: true)
            chatShareContinuation = nil
            return true
        } catch {
            showToast(AppString("发送失败"))
            return false
        }
    }

    /// The picker went away, sent or not.
    func finishChatShare() {
        chatShare = nil
        chatShareContinuation?.resume(returning: false)
        chatShareContinuation = nil
    }

    // MARK: Play reminder

    /// §9.3: a native reminder after 60 minutes of continuous play. Counts
    /// foreground time only; a break of 10 minutes or more starts over, and
    /// the count carries across games and reopenings.
    static let reminderInterval: TimeInterval = 60 * 60
    static let breakLength: TimeInterval = 10 * 60
    private static var playedSeconds: TimeInterval = 0
    private static var lastPlayed: Date = .distantPast

    private func startPlayClock() {
        if Date.now.timeIntervalSince(Self.lastPlayed) > Self.breakLength { Self.playedSeconds = 0 }
        playClock?.cancel()
        playClock = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled, let self else { return }
                self.tickPlayClock(30)
            }
        }
    }

    private func tickPlayClock(_ seconds: TimeInterval) {
        guard UIApplication.shared.applicationState == .active, phase == .running else { return }
        if Date.now.timeIntervalSince(Self.lastPlayed) > Self.breakLength + seconds { Self.playedSeconds = 0 }
        Self.playedSeconds += seconds
        Self.lastPlayed = .now
        if Self.playedSeconds >= Self.reminderInterval, !showsPlayReminder,
           paymentPrompt == nil, depositPrompt == nil, withdrawPrompt == nil, stakePrompt == nil {
            Self.playedSeconds = 0
            showsPlayReminder = true
        }
    }

    #if DEBUG
    /// Lets the debug menu show the reminder without waiting an hour.
    func debugTriggerPlayReminder() { showsPlayReminder = true }
    #endif

    // MARK: Failures

    func pageFailed(_ error: Error) {
        let code = (error as NSError).code
        guard code != NSURLErrorCancelled else { return }
        readyTimeout?.cancel()
        phase = .failed(AppString("加载失败"))
    }

    /// §5.1: the web content process died (memory, a WebKit crash). Say so,
    /// load the entry again; the game reconnects to its match by itself.
    func contentProcessDidTerminate() {
        guard !isClosed else { return }
        showToast(AppString("游戏已重启"))
        loadEntry()
    }

    // MARK: Menu

    func setMuted(_ muted: Bool) {
        isMuted = muted
        audio?.setMuted(muted)
    }

    /// 清除本游戏数据 (§5.1, §10.5): this game's web storage, its cloud save
    /// and grants on the server, the mute setting, and the consent — then
    /// out, so the next start asks again as for a new game.
    func clearData() async {
        let store = GameWebViewFactory.dataStore(for: slug)
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        var serverCleared = true
        do { try await backend.clearData(slug: slug) } catch { serverCleared = false }
        UserDefaults.standard.removeObject(forKey: "games.audio.muted.\(package?.gameID ?? slug)")
        MiniAppGate.revokeConsent(for: GameLauncher.consentKey(for: app))
        ToastCenter.shared.show(serverCleared
            ? AppString("已清除本游戏数据")
            : AppString("已清除本机数据，云端数据稍后再试"))
        close()
    }

    // MARK: Exit

    /// The capsule's ✕ and `nl.exit()`: straight out, unless the game said a
    /// match is on.
    func requestExit() {
        if exitGuardOn, phase == .running {
            isConfirmingExit = true
        } else {
            close()
        }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        readyTimeout?.cancel()
        toastTask?.cancel()
        finishPayment(false)
        finishDeposit(nil)
        finishWithdraw(nil)
        finishStake(nil)
        finishShareChoice(nil)
        finishChatShare()
        finishSignIn()
        playClock?.cancel()
        if Self.current === self { Self.current = nil }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        audio?.teardown()
        if let webView {
            webView.stopLoading()
            webView.configuration.userContentController.removeAllScriptMessageHandlers()
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
        }
        GamePackageManager.shared.markRunning(slug, false)
        onClose?()
    }

    // MARK: App lifecycle

    private func observeApp() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didEnterBackground() }
        })
        observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.willEnterForeground() }
        })
        observers.append(center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.memoryWarning() }
        })
    }

    private func didEnterBackground() {
        audio?.suspend()
        bridge?.dispatch("lifecycle.pause")
    }

    private func willEnterForeground() {
        audio?.resume()
        bridge?.dispatch("lifecycle.resume")
    }

    func memoryWarning() {
        audio?.releaseBuffers()
        bridge?.dispatch("lifecycle.memoryWarning")
    }
}

/// An invite on its way to forum chat.
struct GameChatShare: Identifiable {
    let id = UUID()
    let text: String
    let link: URL
}

private extension GameSession.Phase {
    var isFailedLoad: Bool {
        if case .failed = self { return true }
        return false
    }
}
