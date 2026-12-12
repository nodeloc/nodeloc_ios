//
//  SVGImageView.swift
//  nodeloc
//
//  SVG pictures in posts, drawn by WebKit.
//
//  ImageIO cannot decode SVG, so `CachedRemoteImage` dropped these files and
//  the post showed an empty frame. WebKit can draw them, and it also runs
//  their SMIL and CSS animations. Animation is the reason posts accept SVG.
//
//  The file goes into an `<img>`; it is never loaded as the page. Inside an
//  image, an SVG cannot run script or fetch anything. The site's own pages
//  rely on the same rule. The server cleans its uploads too, but a post can
//  link an SVG from anywhere. The server also sends its SVGs as attachments,
//  so loading one directly would be a download.
//

import SwiftUI
import WebKit

extension URL {
    /// Judged by the path, which is how the server stores them (`….svg`).
    var isSVG: Bool { pathExtension.lowercased() == "svg" }
}

/// An SVG picture with a placeholder until it has loaded.
///
/// Like the image views it stands in for, it takes no touches. The tap that
/// opens the viewer, and the viewer's pinch and pan, belong to the views
/// around it.
struct RemoteSVGImage<Placeholder: View>: View {
    let url: URL
    /// Fill the frame and crop, instead of fitting inside it.
    var fill = false
    @ViewBuilder let placeholder: Placeholder

    @State private var loadedURL: URL?

    var body: some View {
        ZStack {
            if loadedURL != url {
                placeholder
            }
            SVGWebView(url: url, fill: fill) { loadedURL = url }
                // Hidden rather than absent while it loads: an absent view
                // would not load at all.
                .opacity(loadedURL == url ? 1 : 0)
        }
    }
}

private struct SVGWebView: UIViewRepresentable {
    let url: URL
    let fill: Bool
    let onLoad: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.isUserInteractionEnabled = false
        webView.accessibilityElementsHidden = true
        webView.navigationDelegate = context.coordinator
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.onLoad = onLoad
        let page = Self.document(showing: url, fill: fill)
        guard page != context.coordinator.page else { return }
        context.coordinator.page = page
        webView.loadHTMLString(page, baseURL: DiscourseConfig.baseURL)
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.stopLoading()
        webView.navigationDelegate = nil
    }

    private static func document(showing url: URL, fill: Bool) -> String {
        let source = url.absoluteString
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        return """
        <!DOCTYPE html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1, \
        maximum-scale=1, user-scalable=no">
        <style>
        html, body { margin: 0; padding: 0; width: 100%; height: 100%; \
        overflow: hidden; background: transparent; }
        img { display: block; width: 100%; height: 100%; \
        object-fit: \(fill ? "cover" : "contain"); }
        </style>
        </head>
        <body><img src="\(source)" alt=""></body>
        </html>
        """
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var page: String?
        var onLoad: (() -> Void)?

        // The load event waits for the picture, so the placeholder stays
        // until there is something to show.
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            onLoad?()
        }

        // The page is the one written above. Nothing in it should take the
        // view anywhere else.
        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            decisionHandler(navigationAction.navigationType == .other ? .allow : .cancel)
        }
    }
}
