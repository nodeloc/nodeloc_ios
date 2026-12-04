//
//  GameBridge.swift
//  nodeloc
//
//  The JS ⇄ native bridge (docs/game-container-design.md §6.2–§6.4).
//
//  Requests arrive through `window.webkit.messageHandlers.nlBridge` as
//  `{v:1, id, method, params}`; `WKScriptMessageHandlerWithReply` turns the
//  reply into the promise the SDK awaits, so there is no callback table. A
//  request without an `id` (audio.play, haptics.impact) is fire-and-forget:
//  it runs, and nothing is sent back. Events go the other way through
//  `window.__nlDispatch({v:1, event, data})`.
//
//  Before any module sees a call, the bridge checks that it came from the
//  game's own main frame and that the method's scope was both declared by the
//  package and approved by review.
//

import Foundation
import WebKit

/// §6.3.
nonisolated enum GameBridgeErrorCode: String, Sendable {
    case notSupported = "NOT_SUPPORTED"
    case scopeDenied = "SCOPE_DENIED"
    case userCancelled = "USER_CANCELLED"
    /// Not signed in to the forum, or the session expired (the token call got
    /// a 401). The game shows its sign-in screen and calls `auth.login`.
    case authRequired = "AUTH_REQUIRED"
    case invalidParams = "INVALID_PARAMS"
    case rateLimited = "RATE_LIMITED"
    case network = "NETWORK"
    case `internal` = "INTERNAL"
}

nonisolated struct GameBridgeError: Error, Sendable {
    let code: GameBridgeErrorCode
    let message: String

    init(_ code: GameBridgeErrorCode, _ message: String = "") {
        self.code = code
        self.message = message
    }

    static func invalid(_ message: String) -> GameBridgeError { GameBridgeError(.invalidParams, message) }

    /// Server failures as the game sees them: no network vs. anything else.
    static func from(_ error: Error) -> GameBridgeError {
        if let bridge = error as? GameBridgeError { return bridge }
        if let api = error as? DiscourseError {
            if case .transport = api { return GameBridgeError(.network, api.localizedDescription) }
            if api.statusCode == 429 { return GameBridgeError(.rateLimited, api.localizedDescription) }
            if api.statusCode == 401 { return GameBridgeError(.authRequired, AppString("请先登录")) }
            return GameBridgeError(.internal, api.localizedDescription)
        }
        return GameBridgeError(.internal, error.localizedDescription)
    }
}

/// The parameters of one call, with typed readers that fail as
/// `INVALID_PARAMS`.
struct GameBridgeParams {
    let raw: [String: Any]

    func string(_ key: String) throws -> String {
        guard let value = raw[key] as? String, !value.isEmpty else { throw GameBridgeError.invalid("\(key) must be a string") }
        return value
    }
    func optionalString(_ key: String) -> String? { raw[key] as? String }
    func double(_ key: String) -> Double? { (raw[key] as? NSNumber)?.doubleValue }
    func bool(_ key: String) -> Bool? { (raw[key] as? NSNumber)?.boolValue }
    func int(_ key: String) -> Int? { (raw[key] as? NSNumber)?.intValue }
    func strings(_ key: String) throws -> [String] {
        guard let value = raw[key] as? [String] else { throw GameBridgeError.invalid("\(key) must be a string array") }
        return value
    }
}

/// One group of methods (`audio.*`, `haptics.*`, …).
@MainActor
protocol GameBridgeModule: AnyObject {
    /// Full method names this module answers.
    var methods: Set<String> { get }
    /// Returns a JSON-compatible value (or nil for `undefined`).
    func handle(_ method: String, params: GameBridgeParams) async throws -> Any?
    /// The page went away (exit or reload after a crash).
    func reset()
}

extension GameBridgeModule {
    func reset() {}
}

@MainActor
final class GameBridge: NSObject, WKScriptMessageHandlerWithReply {
    static let handlerName = "nlBridge"
    static let protocolVersion = 1

    private let gameID: String
    private var modules: [String: GameBridgeModule] = [:]
    private(set) var grantedScopes: Set<String>
    weak var webView: WKWebView?

    init(gameID: String, grantedScopes: Set<String>) {
        self.gameID = gameID.lowercased()
        self.grantedScopes = grantedScopes
    }

    func register(_ module: GameBridgeModule) {
        for method in module.methods { modules[method] = module }
    }

    func resetModules() {
        var seen = Set<ObjectIdentifier>()
        for module in modules.values where seen.insert(ObjectIdentifier(module)).inserted {
            module.reset()
        }
    }

    // MARK: Scopes

    /// Scopes that unlock a method — any one of them is enough. Methods not
    /// listed (lifecycle, system, ui) need none.
    static func requiredScopes(for method: String) -> Set<String>? {
        if method.hasPrefix("audio.") { return ["game.audio"] }
        if method.hasPrefix("haptics.") { return ["game.haptics"] }
        if method.hasPrefix("auth.") { return ["game.identity"] }
        if method.hasPrefix("share.") { return ["game.share"] }
        switch method {
        case "energy.getWallet", "energy.getHistory", "energy.claimDaily", "energy.withdraw":
            // Reading the wallet is implied by any energy scope.
            return ["game.energy.read", "game.energy.stake", "game.energy.pay"]
        case "energy.confirmStake":
            return ["game.energy.stake"]
        case "energy.deposit", "energy.requestPayment":
            // The order kind (ticket vs item) is only known server-side, so
            // either spending scope opens the sheet; the server checks the
            // order against the token's scopes.
            return ["game.energy.stake", "game.energy.pay"]
        default:
            return method.hasPrefix("energy.") ? ["game.energy.stake", "game.energy.pay"] : nil
        }
    }

    func isAllowed(_ method: String) -> Bool {
        guard let required = Self.requiredScopes(for: method) else { return true }
        return !required.isDisjoint(with: grantedScopes)
    }

    /// `nl.system.getInfo().capabilities`: what actually works here, so the
    /// game can degrade without knowing the platform.
    var capabilities: [String] {
        var list = modules.keys.filter(isAllowed)
        #if !DEBUG
        list.removeAll { $0 == "debug.log" }
        #endif
        // §9.6: whether staked play is offered on this client at all.
        if grantedScopes.contains("game.energy.stake") { list.append("energy.stake") }
        return list.sorted()
    }

    // MARK: Messages

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) async -> (Any?, String?) {
        // Only the game's own top-level document may call in.
        let origin = message.frameInfo.securityOrigin
        guard message.frameInfo.isMainFrame,
              origin.protocol.lowercased() == GameSchemeHandler.scheme,
              origin.host.lowercased() == gameID
        else { return (nil, "forbidden") }

        guard let request = Self.decode(message.body) else {
            return (Self.reply(id: nil, error: GameBridgeError.invalid("malformed request")), nil)
        }
        let id = request.id
        guard let module = modules[request.method] else {
            return id == nil ? (nil, nil) : (Self.reply(id: id, error: GameBridgeError(.notSupported, request.method)), nil)
        }
        guard isAllowed(request.method) else {
            return id == nil ? (nil, nil) : (Self.reply(id: id, error: GameBridgeError(.scopeDenied, request.method)), nil)
        }
        let params = GameBridgeParams(raw: request.params)

        // Fire-and-forget: answer at once, run the call after.
        guard let id else {
            Task { _ = try? await module.handle(request.method, params: params) }
            return (nil, nil)
        }
        do {
            let result = try await module.handle(request.method, params: params)
            return (Self.reply(id: id, result: result), nil)
        } catch {
            return (Self.reply(id: id, error: GameBridgeError.from(error)), nil)
        }
    }

    private struct Request {
        let id: String?
        let method: String
        let params: [String: Any]
    }

    /// Accepts the object itself or its JSON text.
    private static func decode(_ body: Any) -> Request? {
        var object = body as? [String: Any]
        if object == nil, let text = body as? String, let data = text.data(using: .utf8) {
            object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        guard let object, let method = object["method"] as? String, !method.isEmpty else { return nil }
        if let version = (object["v"] as? NSNumber)?.intValue, version > protocolVersion { return nil }
        let id: String? = (object["id"] as? String) ?? (object["id"] as? NSNumber)?.stringValue
        return Request(id: id, method: method, params: object["params"] as? [String: Any] ?? [:])
    }

    private static func reply(id: String?, result: Any?) -> [String: Any] {
        ["v": protocolVersion, "id": id ?? NSNull(), "ok": true, "result": result ?? NSNull()]
    }

    private static func reply(id: String?, error: GameBridgeError) -> [String: Any] {
        ["v": protocolVersion, "id": id ?? NSNull(), "ok": false,
         "error": ["code": error.code.rawValue, "message": error.message]]
    }

    // MARK: Events

    /// `{v:1, event, data}` into the page; the SDK fans it out to listeners.
    func dispatch(_ event: String, data: [String: Any] = [:]) {
        guard let webView else { return }
        let payload: [String: Any] = ["v": Self.protocolVersion, "event": event, "data": data]
        guard let json = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: json, encoding: .utf8) else { return }
        webView.evaluateJavaScript(
            "window.__nlDispatch && window.__nlDispatch(\(text));",
            in: nil, in: .page, completionHandler: nil
        )
    }

    /// The script injected at document start, before any game code: tells the
    /// SDK it is inside the iOS host (§5.2, §6.1).
    static func bootstrapScript() -> WKUserScript {
        let info: [String: Any] = [
            "platform": "ios",
            "sdkProtocol": protocolVersion,
            "clientVersion": DiscourseConfig.appVersion,
        ]
        let json = (try? JSONSerialization.data(withJSONObject: info)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let source = "Object.defineProperty(window, '__NL_NATIVE__', {value: Object.freeze(\(json)), writable: false, configurable: false});"
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)
    }
}

/// `WKUserContentController` keeps its handlers strongly; this breaks the
/// cycle web view → controller → bridge → session → web view.
final class WeakGameBridgeHandler: NSObject, WKScriptMessageHandlerWithReply {
    weak var bridge: GameBridge?

    init(_ bridge: GameBridge) {
        self.bridge = bridge
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) async -> (Any?, String?) {
        guard let bridge else { return (nil, "gone") }
        return await bridge.userContentController(userContentController, didReceive: message)
    }
}
