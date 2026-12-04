//
//  GameWebView.swift
//  nodeloc
//
//  The game's WKWebView (docs/game-container-design.md §5.2, §10.1):
//
//  * its own `WKWebsiteDataStore` per game — no forum cookies, storage kept
//    apart from every other game and clearable on its own;
//  * the package served by `GameSchemeHandler` as `nlgame://{id}/…`;
//  * `__NL_NATIVE__` injected at document start and the `nlBridge` reply
//    handler in the page world;
//  * navigation pinned to the game's own origin — https links ask before
//    leaving for the browser, `window.open` does nothing;
//  * a canvas, not a document: no scrolling, no selection, no back swipe.
//

import CryptoKit
import SwiftUI
import UIKit
import WebKit

enum GameWebViewFactory {
    /// A stable data-store id per game, so storage survives relaunches.
    static func dataStoreID(for gameID: String) -> UUID {
        var raw = Array(SHA256.hash(data: Data("nodeloc.game.\(gameID.lowercased())".utf8)).prefix(16))
        raw[6] = (raw[6] & 0x0F) | 0x50 // name-based, version 5 style
        raw[8] = (raw[8] & 0x3F) | 0x80 // RFC 4122 variant
        return UUID(uuid: (raw[0], raw[1], raw[2], raw[3], raw[4], raw[5], raw[6], raw[7],
                           raw[8], raw[9], raw[10], raw[11], raw[12], raw[13], raw[14], raw[15]))
    }

    static func dataStore(for gameID: String) -> WKWebsiteDataStore {
        WKWebsiteDataStore(forIdentifier: dataStoreID(for: gameID))
    }

    static func make(
        package: GamePackage,
        schemeHandler: GameSchemeHandler,
        bridge: GameBridge,
        delegate: GameWebViewDelegate,
        inspectable: Bool
    ) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore(for: package.gameID)
        configuration.setURLSchemeHandler(schemeHandler, forURLScheme: GameSchemeHandler.scheme)
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.preferences.isTextInteractionEnabled = false
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.limitsNavigationsToAppBoundDomains = false
        configuration.dataDetectorTypes = []

        let controller = configuration.userContentController
        controller.addUserScript(GameBridge.bootstrapScript())
        controller.addScriptMessageHandler(WeakGameBridgeHandler(bridge), contentWorld: .page, name: GameBridge.handlerName)

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = delegate
        webView.uiDelegate = delegate
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsLinkPreview = false
        webView.isInspectable = inspectable
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.showsVerticalScrollIndicator = false
        webView.scrollView.showsHorizontalScrollIndicator = false
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        bridge.webView = webView
        return webView
    }
}

/// Navigation and UI delegate. Holds the session weakly; the web view keeps
/// its delegates unretained, so the session keeps this alive.
final class GameWebViewDelegate: NSObject, WKNavigationDelegate, WKUIDelegate {
    weak var session: GameSession?
    private let gameID: String

    init(gameID: String) {
        self.gameID = gameID.lowercased()
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        guard let url = navigationAction.request.url else { return .cancel }
        let scheme = url.scheme?.lowercased()
        if scheme == GameSchemeHandler.scheme, url.host?.lowercased() == gameID { return .allow }
        if scheme == "about", url.absoluteString == "about:blank", navigationAction.targetFrame?.isMainFrame == false {
            return .allow
        }
        // A link the reader tapped out of the game: ask, then the browser.
        if scheme == "https", navigationAction.navigationType == .linkActivated || navigationAction.targetFrame == nil {
            session?.confirmExternalLink(url)
        }
        return .cancel
    }

    /// `window.open` / `target=_blank`: never a second web view.
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url, url.scheme?.lowercased() == "https",
           navigationAction.navigationType == .linkActivated {
            session?.confirmExternalLink(url)
        }
        return nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        session?.pageFailed(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        session?.contentProcessDidTerminate()
    }
}

/// Puts the session's web view into the SwiftUI tree. The web view is owned
/// by the session, so a re-render never makes a new one.
struct GameWebViewHost: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ webView: WKWebView, context: Context) {}
}
