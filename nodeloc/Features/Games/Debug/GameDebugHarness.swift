//
//  GameDebugHarness.swift
//  nodeloc
//
//  DEBUG ONLY. Runs the game container with no `/api/v1/games/*` behind it:
//
//  * a built-in test game (vanilla JS, no CDN) with a minimal SDK shim that
//    exercises ready/progress, audio, haptics, identity, share, energy and the
//    exit guard, plus a P0 check of what a `nlgame://` page can use
//    (secure context, Web Audio, IndexedDB, WebSocket, fetch);
//  * any `.nlgame` dropped into the app's Documents/GamesDebug folder.
//
//  The built-in game goes through the real pipeline: it is zipped into a
//  `.nlgame`, signed with a key made for this run (trusted in debug builds
//  only), then downloaded, verified and installed by `GamePackageManager`
//  from a stubbed manifest. A stub backend answers identity and energy calls.
//
//  Open it from the 小游戏和应用 page's 🐞 menu, or launch the app with
//  `-NLDebugGame builtin` (or a file name from GamesDebug).
//

#if DEBUG
import CryptoKit
import SwiftUI

@MainActor
enum GameDebugHarness {
    static let builtInSlug = "nl-test-game"

    /// Opens a game a moment after launch when asked to by the launch
    /// argument `-NLDebugGame <builtin|file.nlgame>`.
    static func scheduleAutolaunch() {
        guard let target = UserDefaults.standard.string(forKey: "NLDebugGame"), !target.isEmpty else { return }
        Task {
            try? await Task.sleep(for: .seconds(3))
            if target == "builtin" {
                launchBuiltIn()
            } else {
                launchLocal(debugFolder.appending(path: target))
            }
        }
    }

    static var debugFolder: URL {
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appending(path: "GamesDebug", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static var localPackages: [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: debugFolder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "nlgame" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    // MARK: Built-in game

    static func launchBuiltIn() {
        do {
            let archive = try buildBuiltInPackage()
            let release = GameRelease(
                version: "0.1.0", build: 1, url: archive.url.absoluteString, sha256: archive.sha256,
                size: archive.size, sig: nil, scopes: allScopes, approvedScopes: allScopes,
                killed: false, status: "active", minClient: nil
            )
            let app = directoryApp(slug: builtInSlug, name: "容器测试游戏", scopes: allScopes)
            GameLauncher.open(app, backend: StubGameBackend(release: release, allowsUnsigned: false))
        } catch {
            ToastCenter.shared.show("测试游戏打包失败：\(error)")
        }
    }

    /// A package dropped into Documents/GamesDebug. Unsigned packages are
    /// allowed here (the debug signature bypass).
    static func launchLocal(_ url: URL) {
        guard let data = try? GameZip.read("manifest.json", from: url),
              let manifest = try? JSONDecoder().decode(GameManifest.self, from: data),
              let sha = try? GameHash.hex(fileAt: url)
        else {
            ToastCenter.shared.show("读不出 \(url.lastPathComponent) 的 manifest.json")
            return
        }
        let scopes = manifest.scopes ?? []
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? nil
        let release = GameRelease(
            version: manifest.version ?? "0", build: manifest.build, url: url.absoluteString, sha256: sha,
            size: size, sig: nil, scopes: scopes, approvedScopes: scopes,
            killed: false, status: "active", minClient: nil
        )
        let app = directoryApp(slug: manifest.id, name: manifest.name ?? manifest.id, scopes: scopes)
        GameLauncher.open(app, backend: StubGameBackend(release: release, allowsUnsigned: true))
    }

    static let allScopes = [
        "game.identity", "game.audio", "game.haptics", "game.share",
        "game.energy.read", "game.energy.stake", "game.energy.pay",
    ]

    private static func directoryApp(slug: String, name: String, scopes: [String]) -> DirectoryApp {
        // Through the decoder, as the directory delivers it.
        try! NodelocJSON.decode(DirectoryApp.self, object: [
            "id": -1, "slug": slug, "name": name, "description": "DEBUG",
            "surface": "game", "kind": "game", "approved_scopes": scopes,
        ] as [String: Any])
    }

    private static var signingKey: Curve25519.Signing.PrivateKey = {
        let key = Curve25519.Signing.PrivateKey()
        GamePackageManager.extraTrustedKeys.append(key.publicKey)
        return key
    }()

    /// Writes the files, `_signature/files.json(.sig)`, and zips them.
    private static func buildBuiltInPackage() throws -> (url: URL, sha256: String, size: Int) {
        var files: [(String, Data)] = [
            ("manifest.json", Data(TestGame.manifest.utf8)),
            ("index.html", Data(TestGame.html.utf8)),
            ("js/nl-sdk-shim.js", Data(TestGame.shim.utf8)),
            ("js/game.js", Data(TestGame.script.utf8)),
            ("sfx/click.wav", TestGame.tone(frequency: 880, seconds: 0.08)),
            ("sfx/deal.wav", TestGame.tone(frequency: 520, seconds: 0.15)),
            ("bgm/loop.wav", TestGame.tone(frequency: 220, seconds: 2.0, volume: 0.15)),
        ]
        let list: [String: Any] = [
            "algorithm": "sha256",
            "files": Dictionary(uniqueKeysWithValues: files.map { ($0.0, GameHash.hex($0.1)) }),
        ]
        let listData = try JSONSerialization.data(withJSONObject: list, options: [.sortedKeys])
        let signature = try signingKey.signature(for: listData)
        files.append(("_signature/files.json", listData))
        files.append(("_signature/files.json.sig", Data(signature.base64EncodedString().utf8)))

        let zip = StoredZipWriter.archive(files)
        let url = FileManager.default.temporaryDirectory.appending(path: "\(builtInSlug)-1.nlgame")
        try zip.write(to: url, options: .atomic)
        return (url, GameHash.hex(zip), zip.count)
    }
}

// MARK: - Stub backend

/// Answers everything the container asks the server, in memory.
@MainActor
final class StubGameBackend: GameBackend {
    private let release: GameRelease
    let allowsUnsignedPackages: Bool
    private var balance = 200
    private var claimed = false
    private var depositedToday = 0
    private var community = 1_234

    init(release: GameRelease, allowsUnsigned: Bool) {
        self.release = release
        self.allowsUnsignedPackages = allowsUnsigned
    }

    private func latency() async { try? await Task.sleep(for: .milliseconds(250)) }

    /// `NODELOC_GAME_SERVICE` in the scheme's environment points the test
    /// game at a local gateway (`ws://127.0.0.1:8090/v1/ws`).
    func gamesConfig() async -> GamesConfig? {
        GamesConfig(enabled: true, prewarm: nil, keyVersion: nil, gameService: ProcessInfo.processInfo.environment["NODELOC_GAME_SERVICE"])
    }

    func manifest(slug: String, etag: String?) async throws -> GameManifestFetch {
        await latency()
        return .fresh(release, raw: try JSONEncoder().encode(release), etag: nil)
    }

    func token(slug: String, build: Int) async throws -> GameTokenGrant {
        await latency()
        let name = DiscourseAuth.shared.username ?? "guest"
        return GameTokenGrant(
            token: "debug.\(slug).\(UUID().uuidString)",
            expiresAt: Date().timeIntervalSince1970 + 900,
            user: .init(id: "g_debug_\(abs(name.hashValue) % 100_000)", username: name, name: name, avatar: nil, tier: 1)
        )
    }

    func wallet() async throws -> GameWallet {
        await latency()
        return GameWallet(balance: balance, dailyFreeClaimable: !claimed, limits: .init(
            stakeToday: 0, stakeCap: 5_000, netLossToday: 0, netLossCap: 1_000,
            depositToday: depositedToday, depositCap: 500
        ))
    }

    func claimDaily() async throws -> GameDailyGrant {
        await latency()
        guard !claimed else { throw GameBridgeError(.rateLimited, "already claimed today") }
        claimed = true
        balance += 200
        return GameDailyGrant(granted: 200, balance: balance)
    }

    func deposit(amount: Int) async throws -> GameDeposit {
        await latency()
        guard amount > 0, amount <= community, depositedToday + amount <= 500 else {
            throw GameBridgeError(.rateLimited, "over the daily deposit cap")
        }
        community -= amount
        depositedToday += amount
        balance += amount
        return GameDeposit(deposited: amount, balance: balance)
    }

    func communityBalance() async throws -> Int { community }

    func withdraw(amount: Int, key: String) async throws -> GameWithdrawal {
        await latency()
        guard amount > 0, amount <= balance else { throw GameBridgeError(.rateLimited, "not withdrawable") }
        balance -= amount
        community += amount
        return GameWithdrawal(withdrawn: amount, balance: balance, withdrawable: max(0, depositedToday - amount))
    }

    func history(game: String?, kinds: [String], cursor: String?, limit: Int) async throws -> GameWalletHistory {
        await latency()
        let entry = GameWalletHistory.Entry(
            id: 1, createdAt: ISO8601DateFormatter().string(from: .now), kind: "daily_grant", label: "每日免费领取",
            amount: 200, balanceAfter: 200
        )
        return GameWalletHistory(entries: claimed ? [entry] : [], nextCursor: nil)
    }

    /// `ticket:50` → a 50-energy ticket.
    func order(token: String) async throws -> GameOrder {
        await latency()
        let parts = token.split(separator: ":")
        let kind = parts.first.map(String.init) ?? "ticket"
        let amount = parts.count > 1 ? Int(parts[1]) ?? 50 : 50
        return GameOrder(id: "debug-\(UUID().uuidString.prefix(8))", kind: kind, amount: amount, title: "测试\(kind)", status: "created")
    }

    func confirmOrder(id: String) async throws -> GameOrderConfirmation {
        await latency()
        return GameOrderConfirmation(status: "paid", orderId: id)
    }

    func clearData(slug: String) async throws {
        await latency()
    }
}

// MARK: - Zip writer

/// Stored (uncompressed) zip, enough to package the test game.
enum StoredZipWriter {
    static func archive(_ files: [(String, Data)]) -> Data {
        var output = Data()
        var central = Data()
        for (path, data) in files {
            let name = Data(path.utf8)
            let crc = CRC32.checksum(data)
            let offset = UInt32(output.count)
            output.append(le32(0x04034B50))
            output.append(le16(20)); output.append(le16(0x0800)); output.append(le16(0))
            output.append(le16(0)); output.append(le16(0x21))
            output.append(le32(crc)); output.append(le32(UInt32(data.count))); output.append(le32(UInt32(data.count)))
            output.append(le16(UInt16(name.count))); output.append(le16(0))
            output.append(name); output.append(data)

            central.append(le32(0x02014B50))
            central.append(le16(20)); central.append(le16(20)); central.append(le16(0x0800)); central.append(le16(0))
            central.append(le16(0)); central.append(le16(0x21))
            central.append(le32(crc)); central.append(le32(UInt32(data.count))); central.append(le32(UInt32(data.count)))
            central.append(le16(UInt16(name.count))); central.append(le16(0)); central.append(le16(0))
            central.append(le16(0)); central.append(le16(0)); central.append(le32(0))
            central.append(le32(offset)); central.append(name)
        }
        let centralOffset = UInt32(output.count)
        output.append(central)
        output.append(le32(0x06054B50))
        output.append(le16(0)); output.append(le16(0))
        output.append(le16(UInt16(files.count))); output.append(le16(UInt16(files.count)))
        output.append(le32(UInt32(central.count))); output.append(le32(centralOffset)); output.append(le16(0))
        return output
    }

    private static func le16(_ value: UInt16) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
    private static func le32(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
}

// MARK: - Menu

/// The 🐞 menu on the apps page.
struct GameDebugMenu: View {
    var body: some View {
        Menu {
            Button("测试游戏（内置）") { GameDebugHarness.launchBuiltIn() }
            ForEach(GameDebugHarness.localPackages, id: \.self) { url in
                Button(url.lastPathComponent) { GameDebugHarness.launchLocal(url) }
            }
            Button("清空游戏缓存", role: .destructive) { GamePackageManager.shared.removeAll() }
        } label: {
            Image(systemName: "ladybug")
        }
        .accessibilityLabel("Game debug")
    }
}
#endif
