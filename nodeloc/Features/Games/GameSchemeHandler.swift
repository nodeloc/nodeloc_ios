//
//  GameSchemeHandler.swift
//  nodeloc
//
//  Serves an installed package to the game's web view as
//  `nlgame://{gameID}/{path}` (docs/game-container-design.md §5.2):
//
//  * only the one game's host, and only files inside its package directory —
//    `..`, absolute paths and links out are refused;
//  * `Content-Type` from the extension, so modules, wasm and fonts load;
//  * the §10.2 Content-Security-Policy on every document;
//  * `.html` and `.js` re-hashed against the signed list as they are served
//    (§3.4), so a file swapped on disk after install doesn't run in here;
//  * byte ranges, which `<audio>`/`<video>` ask for.
//

import Foundation
import WebKit

final class GameSchemeHandler: NSObject, WKURLSchemeHandler {
    nonisolated static let scheme = "nlgame"

    private let package: GamePackage
    /// Tasks WebKit has stopped; answering one of those raises an exception.
    private var stopped: Set<ObjectIdentifier> = []
    /// Called once when a served file doesn't match its signed hash.
    var onTamper: ((String) -> Void)?

    private let gameService: String?
    private let imageOrigins: [String]

    init(package: GamePackage, gameService: String? = nil, imageOrigins: [String] = []) {
        self.gameService = gameService
        self.imageOrigins = imageOrigins
        self.package = package
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let id = ObjectIdentifier(urlSchemeTask)
        stopped.remove(id)
        let request = urlSchemeTask.request
        let package = self.package
        let gameService = self.gameService
        let imageOrigins = self.imageOrigins
        Task {
            let outcome = await Task.detached(priority: .userInitiated) {
                Self.respond(to: request, package: package, gameService: gameService, imageOrigins: imageOrigins)
            }.value
            guard !self.stopped.contains(id) else {
                self.stopped.remove(id)
                return
            }
            switch outcome {
            case .success(let response, let body):
                urlSchemeTask.didReceive(response)
                urlSchemeTask.didReceive(body)
                urlSchemeTask.didFinish()
            case .tampered(let path):
                self.onTamper?(path)
                urlSchemeTask.didFailWithError(URLError(.cannotDecodeContentData))
            case .failure(let error):
                urlSchemeTask.didFailWithError(error)
            }
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        stopped.insert(ObjectIdentifier(urlSchemeTask))
    }

    // MARK: Responding

    nonisolated enum Outcome: Sendable {
        case success(HTTPURLResponse, Data)
        case tampered(String)
        case failure(URLError)
    }

    nonisolated static func respond(
        to request: URLRequest, package: GamePackage, gameService: String? = nil, imageOrigins: [String] = []
    ) -> Outcome {
        guard let url = request.url, url.scheme?.lowercased() == scheme,
              url.host?.lowercased() == package.gameID.lowercased()
        else { return .failure(URLError(.unsupportedURL)) }

        var path = url.path(percentEncoded: false)
        if path.hasPrefix("/") { path.removeFirst() }
        if path.isEmpty || path.hasSuffix("/") { path += "index.html" }

        guard let file = package.resolve(path) else {
            return .success(notFound(url), Data("Not found".utf8))
        }
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else {
            return .failure(URLError(.cannotOpenFile))
        }
        let ext = file.pathExtension.lowercased()
        if ext == "html" || ext == "htm" || ext == "js" || ext == "mjs" {
            guard let expected = package.expectedHash(for: path), GameHash.hex(data) == expected else {
                return .tampered(path)
            }
        }

        let mime = mimeType(for: ext)
        var headers: [String: String] = [
            "Content-Type": mime,
            "Cache-Control": "no-cache",
            "X-Content-Type-Options": "nosniff",
            "Accept-Ranges": "bytes",
        ]
        if mime.hasPrefix("text/html") {
            headers["Content-Security-Policy"] = contentSecurityPolicy(for: package.manifest, gameService: gameService, imageOrigins: imageOrigins)
        }

        // Single byte range only, which is all media elements ask for.
        if let range = request.value(forHTTPHeaderField: "Range"), let bounds = byteRange(range, length: data.count) {
            headers["Content-Range"] = "bytes \(bounds.lowerBound)-\(bounds.upperBound - 1)/\(data.count)"
            headers["Content-Length"] = String(bounds.count)
            let response = HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: headers)!
            return .success(response, data.subdata(in: bounds))
        }
        headers["Content-Length"] = String(data.count)
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        return .success(response, data)
    }

    nonisolated private static func notFound(_ url: URL) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: [
            "Content-Type": "text/plain; charset=utf-8",
        ])!
    }

    /// `bytes=a-b`, `bytes=a-`, `bytes=-n`.
    nonisolated static func byteRange(_ header: String, length: Int) -> Range<Int>? {
        guard header.hasPrefix("bytes="), length > 0 else { return nil }
        let spec = header.dropFirst(6)
        guard !spec.contains(","), let dash = spec.firstIndex(of: "-") else { return nil }
        let start = Int(spec[..<dash])
        let end = Int(spec[spec.index(after: dash)...])
        switch (start, end) {
        case let (start?, end?) where start <= end && start < length:
            return start..<min(end + 1, length)
        case let (start?, nil) where start < length:
            return start..<length
        case let (nil, suffix?) where suffix > 0:
            return max(0, length - suffix)..<length
        default:
            return nil
        }
    }

    /// §10.2. No remote scripts at all: what review saw is what runs.
    nonisolated static func contentSecurityPolicy(
        for manifest: GameManifest, gameService: String? = nil, imageOrigins: [String] = []
    ) -> String {
        let site = DiscourseConfig.baseURL
        let siteOrigin = "\(site.scheme ?? "https")://\(site.host ?? "www.nodeloc.com")\(site.port.map { ":\($0)" } ?? "")"
        // The service address came from our own config and was checked by
        // GameSession.acceptableService; its origin is enough.
        let service = gameService.flatMap(URL.init(string:)).flatMap { url -> String? in
            guard let scheme = url.scheme, let host = url.host else { return nil }
            return "\(scheme)://\(host)\(url.port.map { ":\($0)" } ?? "")"
        }
        let connect = (manifest.network?.connect ?? []).filter(isSafeSource) + (service.map { [$0] } ?? [])
        // Avatars on the storage host (from our own config, so only its origin).
        let avatarHosts = imageOrigins.compactMap(URL.init(string:)).compactMap { url -> String? in
            guard url.scheme == "https" || url.scheme == "http", let host = url.host else { return nil }
            return "\(url.scheme!)://\(host)\(url.port.map { ":\($0)" } ?? "")"
        }
        let images = (manifest.network?.img ?? []).filter(isSafeSource) + avatarHosts
        return [
            "default-src 'self'",
            "script-src 'self' 'wasm-unsafe-eval'",
            "style-src 'self' 'unsafe-inline'",
            (["img-src 'self' data: blob:", "\(siteOrigin)/"] + images).joined(separator: " "),
            "media-src 'self' blob:",
            "font-src 'self' data:",
            (["connect-src 'self' wss://play.nodeloc.com", "\(siteOrigin)/api/v1/games/"] + connect).joined(separator: " "),
            "frame-src 'none'",
            "object-src 'none'",
            "base-uri 'none'",
            "form-action 'none'",
        ].joined(separator: "; ")
    }

    /// A source from the manifest may only be an https/wss origin or path —
    /// never a keyword (`'unsafe-eval'`), a wildcard or something that ends
    /// the directive.
    nonisolated private static func isSafeSource(_ source: String) -> Bool {
        guard source.hasPrefix("https://") || source.hasPrefix("wss://") else { return false }
        return !source.contains(where: { $0 == ";" || $0 == "'" || $0 == "," || $0 == "*" || $0.isWhitespace })
    }

    nonisolated static func mimeType(for ext: String) -> String {
        switch ext {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json", "map": return "application/json; charset=utf-8"
        case "wasm": return "application/wasm"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "avif": return "image/avif"
        case "svg": return "image/svg+xml"
        case "ico": return "image/x-icon"
        case "ktx2": return "image/ktx2"
        case "mp3": return "audio/mpeg"
        case "m4a", "aac": return "audio/mp4"
        case "wav": return "audio/wav"
        case "ogg", "oga": return "audio/ogg"
        case "caf": return "audio/x-caf"
        case "mp4", "m4v": return "video/mp4"
        case "webm": return "video/webm"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "txt", "atlas", "fnt": return "text/plain; charset=utf-8"
        case "xml", "plist": return "application/xml"
        case "bin", "skel": return "application/octet-stream"
        default: return "application/octet-stream"
        }
    }
}
