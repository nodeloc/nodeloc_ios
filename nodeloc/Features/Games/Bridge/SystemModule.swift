//
//  SystemModule.swift
//  nodeloc
//
//  Lifecycle, system info and the bits of native UI a game may drive
//  (docs/game-container-design.md §6.4 — no scope needed for any of these).
//

import UIKit

@MainActor
final class GameSystemModule: GameBridgeModule {
    weak var session: GameSession?

    init(session: GameSession) {
        self.session = session
    }

    let methods: Set<String> = [
        "ready", "setLoadingProgress", "exit",
        "lifecycle.setExitGuard",
        "system.getInfo",
        "ui.getCapsuleRect", "ui.toast", "ui.requestFullscreen",
        "debug.log",
    ]

    func handle(_ method: String, params: GameBridgeParams) async throws -> Any? {
        guard let session else { throw GameBridgeError(.internal, "closed") }
        switch method {
        case "ready":
            session.markReady()
            return nil
        case "setLoadingProgress":
            guard let value = params.double("p") ?? params.double("progress") else {
                throw GameBridgeError.invalid("p must be a number")
            }
            session.setLoadingProgress(value)
            return nil
        case "exit":
            session.requestExit()
            return nil
        case "lifecycle.setExitGuard":
            session.setExitGuard(params.bool("on") ?? false, message: params.optionalString("message"))
            return nil
        case "system.getInfo":
            return info(session)
        case "ui.getCapsuleRect":
            let rect = session.capsuleRect
            return ["x": rect.minX, "y": rect.minY, "width": rect.width, "height": rect.height]
        case "ui.toast":
            let text = try params.string("text")
            session.showToast(String(text.prefix(80)))
            return nil
        case "ui.requestFullscreen":
            // Native is always full screen.
            return nil
        case "debug.log":
            #if DEBUG
            print("[Game \(session.slug)] \(params.optionalString("message") ?? String(describing: params.raw))")
            #endif
            return nil
        default:
            throw GameBridgeError(.notSupported, method)
        }
    }

    private func info(_ session: GameSession) -> [String: Any] {
        let insets = session.safeArea
        return [
            "platform": "ios",
            "osVersion": UIDevice.current.systemVersion,
            "clientVersion": DiscourseConfig.appVersion,
            "sdkProtocol": GameBridge.protocolVersion,
            "locale": Locale.current.identifier(.bcp47),
            "safeArea": ["top": insets.top, "right": insets.right, "bottom": insets.bottom, "left": insets.left],
            "pixelRatio": session.pixelRatio,
            "capabilities": session.bridge?.capabilities ?? [],
            "launch": session.launchRoom.map { ["room": $0] } ?? [String: String](),
            "gameService": session.gameService ?? NSNull(),
        ]
    }
}

// MARK: - Haptics

/// `game.haptics` (§6.4): prepared generators, at most one tap per 50ms —
/// anything faster is dropped, not queued.
@MainActor
final class GameHapticsModule: GameBridgeModule {
    let methods: Set<String> = ["haptics.impact", "haptics.notify", "haptics.selection"]

    private var impacts: [String: UIImpactFeedbackGenerator] = [:]
    private let notification = UINotificationFeedbackGenerator()
    private let selection = UISelectionFeedbackGenerator()
    private var last: Date = .distantPast
    static let minimumInterval: TimeInterval = 0.05

    init() {
        let styles: [String: UIImpactFeedbackGenerator.FeedbackStyle] = [
            "light": .light, "medium": .medium, "heavy": .heavy, "rigid": .rigid, "soft": .soft,
        ]
        for (name, style) in styles {
            let generator = UIImpactFeedbackGenerator(style: style)
            generator.prepare()
            impacts[name] = generator
        }
        notification.prepare()
        selection.prepare()
    }

    func handle(_ method: String, params: GameBridgeParams) async throws -> Any? {
        let now = Date()
        guard now.timeIntervalSince(last) >= Self.minimumInterval else { return nil }
        switch method {
        case "haptics.impact":
            let style = params.optionalString("style") ?? "medium"
            guard let generator = impacts[style] else { throw GameBridgeError.invalid("unknown style") }
            generator.impactOccurred()
            generator.prepare()
        case "haptics.notify":
            let kinds: [String: UINotificationFeedbackGenerator.FeedbackType] = [
                "success": .success, "warning": .warning, "error": .error,
            ]
            guard let kind = kinds[params.optionalString("type") ?? "success"] else {
                throw GameBridgeError.invalid("unknown type")
            }
            notification.notificationOccurred(kind)
            notification.prepare()
        case "haptics.selection":
            selection.selectionChanged()
            selection.prepare()
        default:
            throw GameBridgeError(.notSupported, method)
        }
        last = now
        return nil
    }
}

// MARK: - Identity

/// `game.identity` (§6.4, §7.2): the game gets a per-game anonymous id, the
/// name and avatar the consent sheet said it would, and a short-lived token
/// for the game service. The forum credential stays in native code.
@MainActor
final class GameAuthModule: GameBridgeModule {
    weak var session: GameSession?
    private var grant: GameTokenGrant?
    private var pending: Task<GameTokenGrant, Error>?

    init(session: GameSession) {
        self.session = session
    }

    let methods: Set<String> = ["auth.getUser", "auth.getToken", "auth.login"]

    func handle(_ method: String, params: GameBridgeParams) async throws -> Any? {
        if method == "auth.login" {
            // The game's own 登录 button. On success the session reloads the
            // game, so this reply rarely reaches anyone.
            guard let session else { throw GameBridgeError(.internal, "closed") }
            guard await session.requestSignIn() else { throw GameBridgeError(.userCancelled) }
            return ["signedIn": true] as [String: Any]
        }
        let grant = try await currentGrant()
        switch method {
        case "auth.getUser":
            var user: [String: Any] = [
                "id": grant.user.id,
                "username": grant.user.username,
                "name": grant.user.name ?? grant.user.username,
                "avatar": grant.user.avatar ?? "",
            ]
            if let tier = grant.user.tier { user["tier"] = tier }
            return user
        case "auth.getToken":
            // Milliseconds, as JS dates are.
            return ["token": grant.token, "expiresAt": grant.expiresAt * 1000]
        default:
            throw GameBridgeError(.notSupported, method)
        }
    }

    /// Reused until a minute before it expires; concurrent callers share one
    /// request.
    private func currentGrant() async throws -> GameTokenGrant {
        if let grant, grant.expiresAt - Date().timeIntervalSince1970 > 60 { return grant }
        if let pending { return try await pending.value }
        guard let session, let build = session.package?.build else { throw GameBridgeError(.internal, "not ready") }
        guard DiscourseAuth.shared.isAuthenticated || session.backend.allowsUnsignedPackages else {
            session.offerSignIn()
            throw GameBridgeError(.authRequired, AppString("请先登录"))
        }
        let backend = session.backend
        let slug = session.slug
        let task = Task { try await backend.token(slug: slug, build: build) }
        pending = task
        defer { pending = nil }
        do {
            let fresh = try await task.value
            grant = fresh
            return fresh
        } catch {
            let bridgeError = GameBridgeError.from(error)
            // The forum session expired under the game: ask once, natively.
            if bridgeError.code == .authRequired { session.offerSignIn() }
            throw bridgeError
        }
    }

    func reset() {
        pending?.cancel()
        pending = nil
        // A reload may follow a sign-in as someone else.
        grant = nil
    }
}

// MARK: - Share

/// `game.share` (§6.4): a deep link back into the game, sent either to people
/// on the forum through chat (a native picker) or through the system share
/// sheet.
@MainActor
final class GameShareModule: GameBridgeModule {
    weak var session: GameSession?

    init(session: GameSession) {
        self.session = session
    }

    let methods: Set<String> = ["share.invite"]

    func handle(_ method: String, params: GameBridgeParams) async throws -> Any? {
        guard let session, let presenter = session.presenter else { throw GameBridgeError(.internal, "closed") }
        let title = try params.string("title")
        let message = [title, params.optionalString("text")].compactMap { $0 }.joined(separator: "\n")
        let link = Self.inviteURL(slug: session.slug, roomCode: params.optionalString("roomCode"))
        var items: [Any] = [message, link]
        // Only an image inside the package; never a URL the game picked.
        if let path = params.optionalString("image") {
            guard let file = session.package?.resolve(path), let image = UIImage(contentsOfFile: file.path) else {
                throw GameBridgeError.invalid("image must be a file in the package")
            }
            items.append(image)
        }
        let shared = await Self.share(session: session, text: message, link: link, items: items, from: presenter)
        return ["shared": shared]
    }

    /// Asks where to (when chat is possible), then shares there.
    static func share(session: GameSession, text: String, link: URL, items: [Any], from presenter: UIViewController) async -> Bool {
        switch await session.askShareChannel() {
        case .chat?:
            return await session.shareToChat(GameChatShare(text: text, link: link))
        case .system?:
            return await present(items: items, from: presenter)
        case nil:
            return false
        }
    }

    /// `https://www.nodeloc.com/games/{slug}?room={code}` (§6.4).
    static func inviteURL(slug: String, roomCode: String?) -> URL {
        var components = URLComponents(url: DiscourseConfig.baseURL, resolvingAgainstBaseURL: false)!
        components.path = "/games/\(slug)"
        if let roomCode, !roomCode.isEmpty {
            components.queryItems = [URLQueryItem(name: "room", value: roomCode)]
        }
        return components.url ?? DiscourseConfig.baseURL
    }

    static func present(items: [Any], from presenter: UIViewController) async -> Bool {
        await withCheckedContinuation { continuation in
            let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
            controller.completionWithItemsHandler = { _, completed, _, _ in
                continuation.resume(returning: completed)
            }
            if let popover = controller.popoverPresentationController {
                popover.sourceView = presenter.view
                popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1)
                popover.permittedArrowDirections = []
            }
            presenter.topmostPresented.present(controller, animated: true)
        }
    }
}

extension UIViewController {
    /// The controller currently on top of this one's presentation chain.
    var topmostPresented: UIViewController {
        var top: UIViewController = self
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }
}
