//
//  GamePackage.swift
//  nodeloc
//
//  An installed, verified game package and the two files that describe it:
//  `manifest.json` (what the game is and how it wants to run, §3.2) and
//  `_signature/files.json` (every file's SHA-256, signed by the platform, §3.4).
//

import CryptoKit
import Foundation

/// `manifest.json` at the package root. Only `id`, `build` and `entry` are
/// required; everything else has a sensible default.
nonisolated struct GameManifest: Codable, Sendable {
    nonisolated struct Audio: Codable, Sendable {
        let preload: [String]?
        let bgm: String?
        /// `"playback"` asks for an exclusive audio session; reviewed per game.
        let session: String?
    }

    nonisolated struct Network: Codable, Sendable {
        let connect: [String]?
        let img: [String]?
    }

    let schema: Int?
    let id: String
    let name: String?
    let version: String?
    let build: Int
    let entry: String?
    let engine: String?
    /// `portrait`, `landscape` or `auto`.
    let orientation: String?
    let statusBar: String?
    let deferSystemGestures: Bool?
    /// `#rrggbb`, painted behind the loading screen and the web view.
    let background: String?
    let sdk: String?
    let minClient: [String: String]?
    let scopes: [String]?
    let audio: Audio?
    let network: Network?
    let ageRating: String?

    var entryPath: String { entry ?? "index.html" }
}

/// A package on disk that passed verification. Immutable and `Sendable`, so
/// the scheme handler can serve from it off the main thread.
nonisolated final class GamePackage: Sendable {
    let gameID: String
    let build: Int
    let root: URL
    let manifest: GameManifest
    /// Relative path → lowercase hex SHA-256, from the signed `files.json`.
    let fileHashes: [String: String]

    init(gameID: String, build: Int, root: URL, manifest: GameManifest, fileHashes: [String: String]) {
        self.gameID = gameID
        self.build = build
        self.root = root.standardizedFileURL
        self.manifest = manifest
        self.fileHashes = fileHashes
    }

    /// The entry page as the web view loads it.
    var entryURL: URL {
        URL(string: "\(GameSchemeHandler.scheme)://\(gameID.lowercased())/\(manifest.entryPath)")!
    }

    /// A file inside the package for a relative path from the game, or nil if
    /// the path tries to leave the package (`..`, absolute, symlinks out).
    func resolve(_ relativePath: String) -> URL? {
        guard let components = try? GameZip.safeComponents(relativePath), !components.isEmpty else { return nil }
        let candidate = components.reduce(root) { $0.appending(path: $1, directoryHint: .notDirectory) }
            .standardizedFileURL.resolvingSymlinksInPath()
        let base = root.resolvingSymlinksInPath().path
        guard candidate.path.hasPrefix(base + "/") else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return nil
        }
        return candidate
    }

    /// The relative path's expected hash, for the serve-time re-check.
    func expectedHash(for relativePath: String) -> String? {
        guard let components = try? GameZip.safeComponents(relativePath) else { return nil }
        return fileHashes[components.joined(separator: "/")]
    }
}

// MARK: - Signature

/// Verifies `_signature/files.json.sig` (Ed25519 over the exact bytes of
/// `files.json`) against the platform keys built into the app.
nonisolated enum GameSignature {
    /// Two slots so the platform key can be rotated: ship the new key in one
    /// release, start signing with it in a later one.
    ///
    /// PLACEHOLDERS. These are freshly generated public keys whose private
    /// halves were discarded, so nothing verifies against them until the real
    /// platform keys (held in the backend's KMS) replace them.
    static let platformKeys: [String] = [
        "OGQKczyShfndgnaEie3wPut1g7FYmC4T56qkVqH2Eyo=",
        "xlaCsMf3l3jDVgU4DXGebc85O8tgOjSH9vOKONaXj04=",
    ]

    static var platformPublicKeys: [Curve25519.Signing.PublicKey] {
        var keys = platformKeys
        #if DEBUG
        // A local backend signs with its own throwaway key: put its public
        // half (base64) in the scheme's environment. Debug builds only.
        if let local = ProcessInfo.processInfo.environment["NODELOC_GAMES_PACKAGE_PUBLIC_KEY"], !local.isEmpty {
            keys.append(local)
        }
        #endif
        return keys.compactMap { Data(base64Encoded: $0) }
            .compactMap { try? Curve25519.Signing.PublicKey(rawRepresentation: $0) }
    }

    /// Accepts the signature raw (64 bytes) or base64 text.
    static func verify(filesJSON: Data, signature: Data, keys: [Curve25519.Signing.PublicKey]) -> Bool {
        let raw: Data
        if signature.count == 64 {
            raw = signature
        } else if let text = String(data: signature, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            let decoded = Data(base64Encoded: text) {
            raw = decoded
        } else {
            return false
        }
        return keys.contains { $0.isValidSignature(raw, for: filesJSON) }
    }

    /// `files.json`: `{"algorithm":"sha256","files":{"index.html":"<hex>",…}}`.
    /// The doc fixes the content (every file's SHA-256) but not the layout;
    /// this is the layout the backend's signer is expected to write.
    static func parseFileList(_ data: Data) throws -> [String: String] {
        struct FileList: Decodable {
            let algorithm: String?
            let files: [String: String]
        }
        let list = try JSONDecoder().decode(FileList.self, from: data)
        guard (list.algorithm ?? "sha256").lowercased() == "sha256" else { throw GamePackageError.badSignature }
        return list.files.reduce(into: [:]) { $0[$1.key] = $1.value.lowercased() }
    }
}

nonisolated enum GameHash {
    static func hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Hashes a file in 1MB chunks, so a 20MB package isn't read at once.
    static func hex(fileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

nonisolated enum GamePackageError: Error, Equatable {
    case killed
    case revoked
    case clientTooOld(String)
    case network
    case download
    case checksum
    case badSignature
    case fileMismatch(String)
    case badManifest
    case notInstalled

    /// What the loading screen says. Verification failures all read the same:
    /// the reader can't act on the difference, and the log has the detail.
    var message: String {
        switch self {
        case .killed: return AppString("这个游戏暂时下线了")
        case .revoked: return AppString("这个游戏版本已停用")
        case .clientTooOld(let version): return AppString("需要更新 App 到 \(version) 或更高版本才能玩这个游戏")
        case .network, .notInstalled: return AppString("网络连接失败，请稍后再试")
        case .download: return AppString("游戏下载失败，请稍后再试")
        case .checksum, .badSignature, .fileMismatch, .badManifest: return AppString("游戏文件校验失败，请稍后再试")
        }
    }
}
