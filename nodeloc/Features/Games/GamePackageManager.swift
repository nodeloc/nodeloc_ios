//
//  GamePackageManager.swift
//  nodeloc
//
//  Gets a game's package onto the device and keeps the cache in bounds
//  (docs/game-container-design.md §3.4, §4.1, §4.2):
//
//    manifest (conditional, ETag) → download → whole-file SHA-256 → unzip into
//    {build}.tmp → Ed25519 check of files.json → every file's hash → rename to
//    {build} → LRU trim
//
//  Packages live in Application Support/Games/{id}/{build}/, excluded from
//  backup — not Caches, which the system may empty under a running game.
//
//  P1 scope: downloads happen when the game is opened, in the foreground, and
//  a new build replaces the old one before the game starts. Background and
//  Wi-Fi prewarm downloads, Range resume and "switch on next launch" are left
//  for later (§4.2/§4.3).
//

import CryptoKit
import Foundation

/// Where a step of preparing a game is, for the loading screen.
enum GamePreparePhase: Equatable {
    case checking
    case downloading(Double)
    case verifying
}

/// Everything the container needs to talk to the server about a game. The
/// live one goes to `/api/v1/games/*`; debug builds can swap in a stub.
@MainActor
protocol GameBackend: AnyObject {
    func manifest(slug: String, etag: String?) async throws -> GameManifestFetch
    func token(slug: String, build: Int) async throws -> GameTokenGrant
    func wallet() async throws -> GameWallet
    func claimDaily() async throws -> GameDailyGrant
    func deposit(amount: Int) async throws -> GameDeposit
    func communityBalance() async throws -> Int
    func order(token: String) async throws -> GameOrder
    func confirmOrder(id: String) async throws -> GameOrderConfirmation
    /// Debug packages may be unsigned; the live backend never allows that.
    var allowsUnsignedPackages: Bool { get }
}

@MainActor
final class LiveGameBackend: GameBackend {
    private let client = DiscourseClient()

    func manifest(slug: String, etag: String?) async throws -> GameManifestFetch {
        try await client.gameManifest(slug: slug, etag: etag)
    }
    func token(slug: String, build: Int) async throws -> GameTokenGrant { try await client.gameToken(slug: slug, build: build) }
    func wallet() async throws -> GameWallet { try await client.gameWallet() }
    func claimDaily() async throws -> GameDailyGrant { try await client.claimGameDaily() }
    func deposit(amount: Int) async throws -> GameDeposit { try await client.depositGameEnergy(amount: amount) }
    func communityBalance() async throws -> Int { try await client.communityEnergyBalance() }
    func order(token: String) async throws -> GameOrder { try await client.gameOrder(token: token) }
    func confirmOrder(id: String) async throws -> GameOrderConfirmation { try await client.confirmGameOrder(id: id) }
    var allowsUnsignedPackages: Bool { false }
}

@MainActor
final class GamePackageManager {
    static let shared = GamePackageManager()

    /// §4.2: 300MB, least recently launched first, never the running game or
    /// one played in the last week.
    static let quotaBytes = 300 * 1024 * 1024
    static let protectedAge: TimeInterval = 7 * 24 * 3600

    struct Record: Codable {
        var build: Int
        var version: String?
        var lastLaunch: Date
        var bytes: Int
        var etag: String?
        /// The manifest response the ETag belongs to, re-read on a 304 and
        /// when the server can't be reached.
        var release: Data?
        /// The installed manifest's orientation, so the container can turn
        /// before the package is opened.
        var orientation: String?
    }

    let root: URL
    private var index: [String: Record] = [:]
    private var indexURL: URL { root.appending(path: "index.json") }
    /// Games open right now; never evicted.
    private(set) var running: Set<String> = []

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        root = support.appending(path: "Games", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var directory = root
        try? directory.setResourceValues(values)
        if let data = try? Data(contentsOf: indexURL),
           let saved = try? JSONDecoder().decode([String: Record].self, from: data) {
            index = saved
        }
    }

    // MARK: Prepare

    struct Prepared {
        let package: GamePackage
        /// The manifest response used, or nil when running offline from a
        /// package installed before any manifest was cached.
        let release: GameRelease?
    }

    /// Returns a verified package for `slug`, downloading it first when the
    /// server names a build that isn't installed.
    func prepare(
        slug: String,
        backend: GameBackend,
        progress: @escaping @MainActor (GamePreparePhase) -> Void
    ) async throws -> Prepared {
        progress(.checking)
        let record = index[slug]
        var release: GameRelease?
        do {
            switch try await backend.manifest(slug: slug, etag: installedBuildExists(slug) ? record?.etag : nil) {
            case .fresh(let fresh, let raw, let etag):
                release = fresh
                index[slug, default: Record(build: 0, lastLaunch: .now, bytes: 0)].etag = etag
                index[slug]?.release = raw
            case .notModified:
                release = record?.release.flatMap { try? NodelocJSON.decode(GameRelease.self, from: $0) }
            }
        } catch {
            // §4.1: when the manifest can't be fetched, a cached build may
            // still start (single-player works offline; the game service
            // re-checks the build before any online match).
            guard installedBuildExists(slug), let record else { throw GamePackageError.network }
            let cached = record.release.flatMap { try? NodelocJSON.decode(GameRelease.self, from: $0) }
            let package = try await load(slug: slug, build: record.build, allowUnsigned: backend.allowsUnsignedPackages)
            touch(slug)
            return Prepared(package: package, release: cached)
        }
        guard let release else { throw GamePackageError.network }

        if release.killed == true { throw GamePackageError.killed }
        if release.isRevoked {
            remove(slug)
            throw GamePackageError.revoked
        }
        if let minimum = release.minClient?["ios"], Self.isVersion(DiscourseConfig.appVersion, olderThan: minimum) {
            throw GamePackageError.clientTooOld(minimum)
        }

        if index[slug]?.build == release.build, installedBuildExists(slug),
           let package = try? await load(slug: slug, build: release.build, allowUnsigned: backend.allowsUnsignedPackages) {
            touch(slug)
            return Prepared(package: package, release: release)
        }

        let archive = try await download(release, progress: progress)
        defer { try? FileManager.default.removeItem(at: archive) }
        progress(.verifying)
        let keys = GameSignature.platformPublicKeys + Self.extraTrustedKeys
        let root = self.root
        let allowUnsigned = backend.allowsUnsignedPackages
        let installed = try await Task.detached(priority: .userInitiated) {
            try Self.install(
                archive: archive, expectedSHA: release.sha256, gameID: slug, build: release.build,
                root: root, keys: keys, allowUnsigned: allowUnsigned
            )
        }.value

        // The new build is in place; older ones of this game go.
        removeBuilds(of: slug, except: release.build)
        let etag = index[slug]?.etag
        let raw = index[slug]?.release
        index[slug] = Record(
            build: release.build, version: release.version, lastLaunch: .now,
            bytes: installed.bytes, etag: etag, release: raw,
            orientation: installed.package.manifest.orientation
        )
        save()
        trim()
        return Prepared(package: installed.package, release: release)
    }

    func markRunning(_ slug: String, _ isRunning: Bool) {
        if isRunning { running.insert(slug) } else { running.remove(slug) }
    }

    /// Deletes one game's files (revoked build, 清除本游戏数据 does not call
    /// this — that clears the web data, not the package).
    func remove(_ slug: String) {
        try? FileManager.default.removeItem(at: root.appending(path: slug, directoryHint: .isDirectory))
        index[slug] = nil
        save()
    }

    /// For a future 设置 › 游戏缓存 entry: everything not running.
    func removeAll() {
        for slug in index.keys where !running.contains(slug) { remove(slug) }
    }

    func cachedOrientation(_ slug: String) -> String? { index[slug]?.orientation }

    var totalBytes: Int { index.values.reduce(0) { $0 + $1.bytes } }

    #if DEBUG
    /// Keys a debug harness signed its own package with, trusted alongside
    /// the platform keys in debug builds only.
    static var extraTrustedKeys: [Curve25519.Signing.PublicKey] = []
    #else
    static var extraTrustedKeys: [Curve25519.Signing.PublicKey] { [] }
    #endif

    // MARK: Steps

    private func installedBuildExists(_ slug: String) -> Bool {
        guard let build = index[slug]?.build, build > 0 else { return false }
        return FileManager.default.fileExists(atPath: buildDirectory(slug, build).path)
    }

    private func buildDirectory(_ slug: String, _ build: Int) -> URL {
        root.appending(path: slug, directoryHint: .isDirectory).appending(path: String(build), directoryHint: .isDirectory)
    }

    private func touch(_ slug: String) {
        index[slug]?.lastLaunch = .now
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(index) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    private func load(slug: String, build: Int, allowUnsigned: Bool) async throws -> GamePackage {
        let directory = buildDirectory(slug, build)
        let keys = GameSignature.platformPublicKeys + Self.extraTrustedKeys
        return try await Task.detached(priority: .userInitiated) {
            try Self.openPackage(at: directory, gameID: slug, build: build, keys: keys, allowUnsigned: allowUnsigned, checkFiles: false)
        }.value
    }

    private func download(_ release: GameRelease, progress: @escaping @MainActor (GamePreparePhase) -> Void) async throws -> URL {
        guard let source = URL(string: release.url) else { throw GamePackageError.download }
        let target = FileManager.default.temporaryDirectory.appending(path: "game-\(UUID().uuidString).nlgame")
        progress(.downloading(0))
        if source.isFileURL {
            // Debug packages are already on the device.
            do { try FileManager.default.copyItem(at: source, to: target) } catch { throw GamePackageError.download }
            progress(.downloading(1))
            return target
        }
        let delegate = GameDownloadDelegate { fraction in
            Task { @MainActor in progress(.downloading(fraction)) }
        }
        do {
            // The games CDN is public and must never see forum cookies, so this
            // is the plain shared session rather than `NodelocHTTP`'s.
            let (location, response) = try await URLSession.shared.download(from: source, delegate: delegate)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                throw GamePackageError.download
            }
            try FileManager.default.moveItem(at: location, to: target)
        } catch let error as GamePackageError {
            throw error
        } catch {
            throw GamePackageError.download
        }
        progress(.downloading(1))
        return target
    }

    private func removeBuilds(of slug: String, except build: Int) {
        let directory = root.appending(path: slug, directoryHint: .isDirectory)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name != String(build) {
            try? FileManager.default.removeItem(at: directory.appending(path: name))
        }
    }

    /// LRU by last launch, sparing running games and anything played within
    /// the week, until the cache fits the quota.
    private func trim() {
        var total = totalBytes
        guard total > Self.quotaBytes else { return }
        let cutoff = Date.now.addingTimeInterval(-Self.protectedAge)
        let candidates = index
            .filter { !running.contains($0.key) && $0.value.lastLaunch < cutoff }
            .sorted { $0.value.lastLaunch < $1.value.lastLaunch }
        for (slug, record) in candidates where total > Self.quotaBytes {
            remove(slug)
            total -= record.bytes
        }
    }

    // MARK: Install (off the main actor)

    nonisolated private static func install(
        archive: URL, expectedSHA: String, gameID: String, build: Int,
        root: URL, keys: [Curve25519.Signing.PublicKey], allowUnsigned: Bool
    ) throws -> (package: GamePackage, bytes: Int) {
        let fileManager = FileManager.default
        guard try GameHash.hex(fileAt: archive) == expectedSHA.lowercased() else { throw GamePackageError.checksum }

        let gameDirectory = root.appending(path: gameID, directoryHint: .isDirectory)
        let temporary = gameDirectory.appending(path: "\(build).tmp", directoryHint: .isDirectory)
        let final = gameDirectory.appending(path: String(build), directoryHint: .isDirectory)
        try? fileManager.removeItem(at: temporary)
        try fileManager.createDirectory(at: temporary, withIntermediateDirectories: true)
        do {
            do {
                try GameZip.extract(archive, to: temporary)
            } catch {
                throw GamePackageError.checksum
            }
            let package = try openPackage(at: temporary, gameID: gameID, build: build, keys: keys, allowUnsigned: allowUnsigned, checkFiles: true)
            try? fileManager.removeItem(at: final)
            try fileManager.moveItem(at: temporary, to: final)
            let bytes = directorySize(final)
            let moved = GamePackage(
                gameID: gameID, build: build, root: final,
                manifest: package.manifest, fileHashes: package.fileHashes
            )
            return (moved, bytes)
        } catch {
            try? fileManager.removeItem(at: temporary)
            throw error
        }
    }

    /// Reads and checks a package directory. `checkFiles` hashes every file
    /// (at install); a later launch trusts the files already checked and only
    /// re-verifies the signed list, with `.html`/`.js` re-hashed as they are
    /// served (`GameSchemeHandler`).
    nonisolated private static func openPackage(
        at directory: URL, gameID: String, build: Int,
        keys: [Curve25519.Signing.PublicKey], allowUnsigned: Bool, checkFiles: Bool
    ) throws -> GamePackage {
        let listURL = directory.appending(path: "_signature/files.json")
        let signatureURL = directory.appending(path: "_signature/files.json.sig")
        var hashes: [String: String]
        if let list = try? Data(contentsOf: listURL) {
            let signature = (try? Data(contentsOf: signatureURL)) ?? Data()
            let signed = GameSignature.verify(filesJSON: list, signature: signature, keys: keys)
            guard signed || allowUnsigned else { throw GamePackageError.badSignature }
            do { hashes = try GameSignature.parseFileList(list) } catch { throw GamePackageError.badSignature }
        } else if allowUnsigned {
            hashes = try hashAll(in: directory)
        } else {
            throw GamePackageError.badSignature
        }

        if checkFiles {
            let present = try hashAll(in: directory)
            // Nothing extra, nothing missing, nothing changed.
            guard Set(present.keys) == Set(hashes.keys) else {
                let odd = Set(present.keys).symmetricDifference(hashes.keys).sorted().first ?? "?"
                throw GamePackageError.fileMismatch(odd)
            }
            for (path, hash) in present where hashes[path] != hash {
                throw GamePackageError.fileMismatch(path)
            }
        }

        guard let manifestData = try? Data(contentsOf: directory.appending(path: "manifest.json")),
              let manifest = try? JSONDecoder().decode(GameManifest.self, from: manifestData),
              manifest.id == gameID, manifest.build == build
        else { throw GamePackageError.badManifest }
        return GamePackage(gameID: gameID, build: build, root: directory, manifest: manifest, fileHashes: hashes)
    }

    /// Relative path → hash for every regular file outside `_signature/`.
    nonisolated private static func hashAll(in directory: URL) throws -> [String: String] {
        let base = directory.standardizedFileURL.path
        var result: [String: String] = [:]
        guard let walker = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]
        ) else { return result }
        for case let url as URL in walker {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            // A link could point anywhere; packages have no business with one.
            if values.isSymbolicLink == true { throw GamePackageError.fileMismatch(url.lastPathComponent) }
            guard values.isRegularFile == true else { continue }
            var relative = String(url.standardizedFileURL.path.dropFirst(base.count))
            if relative.hasPrefix("/") { relative.removeFirst() }
            if relative.hasPrefix("_signature/") { continue }
            result[relative] = try GameHash.hex(fileAt: url)
        }
        return result
    }

    nonisolated private static func directorySize(_ directory: URL) -> Int {
        guard let walker = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total = 0
        for case let url as URL in walker {
            total += (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        }
        return total
    }

    /// "3.8.0" < "3.10" — numeric, component by component.
    nonisolated static func isVersion(_ version: String, olderThan minimum: String) -> Bool {
        let lhs = version.split(separator: ".").map { Int($0) ?? 0 }
        let rhs = minimum.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0..<max(lhs.count, rhs.count) {
            let a = index < lhs.count ? lhs[index] : 0
            let b = index < rhs.count ? rhs[index] : 0
            if a != b { return a < b }
        }
        return false
    }
}

/// Reports download progress; the async `download(from:delegate:)` does the
/// rest.
nonisolated private final class GameDownloadDelegate: NSObject, URLSessionDownloadDelegate, Sendable {
    private let onProgress: @Sendable (Double) -> Void

    init(onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}
