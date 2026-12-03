//
//  GamePrewarmer.swift
//  nodeloc
//
//  §4.3 预热, both layers:
//
//  1. Packages. When the app is active and on Wi-Fi (not expensive, not Low
//     Data Mode), it brings `/api/v1/games/config`'s `prewarm` list and the
//     three games played most recently up to their current builds in the
//     background. Throttled to once every 30 minutes; never on cellular.
//  2. The web view. While the games directory is on screen a hidden
//     `WKWebView` sits on `about:blank`, so WebKit's content, GPU and network
//     processes are already running when a game opens. It is released 60s
//     after the directory goes away, or at once on a memory warning.
//
//     Deviation from §4.3: the warm view itself is not handed to the game.
//     A game's view needs its own data store and `nlgame://` handler, and
//     WebKit fixes both when a view is created, so what carries over is the
//     processes, not the instance — and no state can leak into the game.
//

import Network
import UIKit
import WebKit

@MainActor
final class GamePrewarmer {
    static let shared = GamePrewarmer()

    static let interval: TimeInterval = 30 * 60
    static let recentCount = 3
    static let releaseDelay: Duration = .seconds(60)

    private let monitor = NWPathMonitor()
    private var onWiFi = false
    private var lastRun: Date = .distantPast
    private var started = false
    private var pending: Task<Void, Never>?

    private var warmView: WKWebView?
    private var releaseTask: Task<Void, Never>?

    func start() {
        guard !started else { return }
        started = true
        monitor.pathUpdateHandler = { path in
            let wifi = path.status == .satisfied && !path.isExpensive && !path.isConstrained
            Task { @MainActor in GamePrewarmer.shared.networkChanged(wifi: wifi) }
        }
        monitor.start(queue: DispatchQueue(label: "nodeloc.games.prewarm"))
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { GamePrewarmer.shared.schedule() }
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { GamePrewarmer.shared.pending?.cancel() }
        }
        center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { GamePrewarmer.shared.releaseWebView() }
        }
    }

    private func networkChanged(wifi: Bool) {
        let gained = wifi && !onWiFi
        onWiFi = wifi
        if gained { schedule() }
    }

    /// Runs the package prewarm a little after things settle, if due.
    func schedule(force: Bool = false) {
        guard force || Date.now.timeIntervalSince(lastRun) > Self.interval else { return }
        pending?.cancel()
        pending = Task { [weak self] in
            // App idle: after launch work and the first screen.
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            await self?.runPackagePrewarm()
        }
    }

    private func runPackagePrewarm() async {
        guard onWiFi,
              UIApplication.shared.applicationState == .active,
              FeatureFlags.shared.miniGamesEnabled,
              DiscourseAuth.shared.isAuthenticated,
              MiniAppGate.isAgeSatisfied
        else { return }
        lastRun = .now
        let manager = GamePackageManager.shared
        var slugs: [String] = []
        if let config = try? await DiscourseClient().gamesConfig() {
            guard config.enabled != false else { return }
            slugs = config.prewarm ?? []
        }
        for item in manager.installed.prefix(Self.recentCount) where !slugs.contains(item.slug) {
            slugs.append(item.slug)
        }
        let backend = LiveGameBackend()
        for slug in slugs.prefix(6) {
            manager.prewarm(slug: slug, backend: backend)
        }
    }

    // MARK: Web view

    /// The games directory appeared.
    func directoryAppeared() {
        releaseTask?.cancel()
        releaseTask = nil
        schedule()
        guard warmView == nil else { return }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: configuration)
        view.isHidden = true
        view.loadHTMLString("<!doctype html><meta charset=utf-8><canvas></canvas>", baseURL: nil)
        warmView = view
    }

    /// The games directory went away: keep the processes warm a minute
    /// longer, in case a game is opened from somewhere else.
    func directoryDisappeared() {
        releaseTask?.cancel()
        releaseTask = Task { [weak self] in
            try? await Task.sleep(for: Self.releaseDelay)
            guard !Task.isCancelled else { return }
            self?.releaseWebView()
        }
    }

    func releaseWebView() {
        releaseTask?.cancel()
        releaseTask = nil
        warmView?.stopLoading()
        warmView = nil
    }
}
