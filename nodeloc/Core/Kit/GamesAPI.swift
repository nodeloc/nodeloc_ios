//
//  GamesAPI.swift
//  nodeloc
//
//  The mini-game container's calls to the Go backend, all under
//  `/api/v1/games/*` (docs/game-container-design.md §4.1, §7.2, §9.4). They
//  are kept apart from the mini-program calls in `DiscourseAPI.swift` because
//  games run in their own container (`Features/Games`) and share nothing with
//  the server-sandboxed mini apps but the directory.
//
//  None of these endpoints exist yet. The shapes below are the ones the design
//  doc describes; where it leaves a detail open (the order lookup, the wallet
//  routes) the choice is noted on the call. Debug builds can run a game with
//  none of them through `GameDebugHarness`, which swaps in a stub backend.
//
//  Foundation only: this file is also compiled by NodelocKit.
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - Models

/// `GET /api/v1/games/{slug}/manifest` — the build this client should run.
nonisolated struct GameRelease: Codable, Sendable, Equatable {
    let version: String
    let build: Int
    /// The `.nlgame` package, normally on the games CDN.
    let url: String
    /// Hex SHA-256 of the whole package as downloaded.
    let sha256: String
    let size: Int?
    /// Optional detached signature the server may send alongside; the client
    /// trusts the one inside the package (`_signature/files.json.sig`).
    let sig: String?
    /// What the package declares…
    let scopes: [String]?
    /// …and what review granted. Only the intersection is ever used.
    let approvedScopes: [String]?
    /// Kill switch for this one game.
    let killed: Bool?
    /// `active`, `deprecated` or `revoked`. A revoked build is deleted locally.
    let status: String?
    let minClient: [String: String]?

    var isRevoked: Bool { status == "revoked" }
}

/// `GET /api/v1/games/config` — global switches and service addresses.
nonisolated struct GamesConfig: Codable, Sendable {
    let enabled: Bool?
    /// Slugs worth downloading ahead of time (§4.3). Read but not yet acted on.
    let prewarm: [String]?
    let keyVersion: Int?
    let gameService: String?
    /// Where avatars live when storage is on another host; the game CSP's
    /// `img-src` allows them next to the site itself.
    var imageOrigins: [String]? = nil
}

/// `POST /api/v1/games/{slug}/token` — the short-lived, game-scoped token
/// (§7.1) and the identity the game may show (§6.4 `nl.auth.getUser`).
nonisolated struct GameTokenGrant: Codable, Sendable {
    nonisolated struct Player: Codable, Sendable {
        /// Per-game anonymous id, never the forum user id.
        let id: String
        let username: String
        let name: String?
        let avatar: String?
        let tier: Int?
    }
    let token: String
    /// Unix seconds.
    let expiresAt: Double
    let user: Player
}

/// `GET /api/v1/games/wallet` — the one-way game energy wallet (§9.2, §9.4).
nonisolated struct GameWallet: Codable, Sendable {
    nonisolated struct Limits: Codable, Sendable {
        let stakeToday: Int
        let stakeCap: Int
        let netLossToday: Int
        let netLossCap: Int
        let depositToday: Int
        let depositCap: Int
        /// 兑回 (§9.2): today's total, the platform's daily cap and smallest
        /// amount, whether the platform has it on, and how many days withdrawn
        /// energy stays locked from transfers. Absent on older servers.
        var withdrawToday: Int? = nil
        var withdrawCap: Int? = nil
        var withdrawMin: Int? = nil
        var withdrawEnabled: Bool? = nil
        var withdrawLockDays: Int? = nil
    }
    /// What today's limits still allow.
    nonisolated struct Remaining: Codable, Sendable {
        var stake: Int? = nil
        var netLoss: Int? = nil
        var deposit: Int? = nil
        var withdraw: Int? = nil
    }
    /// The reader's own limits (§9.3 自我限制): lower ones apply at once,
    /// higher ones after 24 hours (`pendingRaiseAt`).
    nonisolated struct SelfLimits: Codable, Sendable {
        let stakeCap: Int?
        let netLossCap: Int?
        let pendingStakeCap: Int?
        let pendingNetLossCap: Int?
        let pendingRaiseAt: String?
        let pausedUntil: String?
    }
    /// The platform defaults the self-limits can only go under.
    nonisolated struct PlatformCaps: Codable, Sendable {
        let stakeCap: Int?
        let netLossCap: Int?
        let singleHandCap: Int?
        let depositCap: Int?
    }
    let balance: Int
    /// The part of the balance that can go back to community energy:
    /// deposits and wins against people, not free grants or bot wins.
    var withdrawable: Int? = nil
    let dailyFreeClaimable: Bool
    let limits: Limits
    var remaining: Remaining? = nil
    /// Set while the reader has paused staked tables.
    var pausedUntil: String? = nil
    var selfLimits: SelfLimits? = nil
    var platformCaps: PlatformCaps? = nil

    var pausedUntilDate: Date? { GameWallet.date(pausedUntil ?? selfLimits?.pausedUntil) }
    var isPaused: Bool { (pausedUntilDate ?? .distantPast) > .now }

    static func date(_ string: String?) -> Date? {
        guard let string else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: string) ?? ISO8601DateFormatter().date(from: string)
    }
}

/// `PUT /api/v1/games/wallet/limits` — nil caps mean the platform default;
/// `pauseDays` is 0, 1, 7 or 30.
nonisolated struct GameSelfLimitInput: Sendable {
    var stakeCap: Int?
    var netLossCap: Int?
    var pauseDays: Int = 0
}

nonisolated struct GameDailyGrant: Codable, Sendable {
    let granted: Int
    let balance: Int
}

nonisolated struct GameDeposit: Codable, Sendable {
    let deposited: Int
    let balance: Int
}

/// `POST /api/v1/games/wallet/withdraw`.
nonisolated struct GameWithdrawal: Codable, Sendable {
    let withdrawn: Int
    let balance: Int
    let withdrawable: Int
}

/// `GET /api/v1/games/wallet/history` — one page of the game wallet's
/// ledger, newest first.
nonisolated struct GameWalletHistory: Codable, Sendable {
    nonisolated struct Entry: Codable, Sendable, Identifiable {
        nonisolated struct Game: Codable, Sendable {
            let slug: String
            let name: String
        }
        let id: Int
        let createdAt: String
        /// `deposit`, `withdraw`, `daily_grant`, `win`, `loss`, `stake_hold`…
        let kind: String
        /// The kind in the reader's language, from the server.
        let label: String
        let amount: Int
        let balanceAfter: Int
        var withdrawableDelta: Int? = nil
        var withdrawableAfter: Int? = nil
        var game: Game? = nil
        var roomId: String? = nil
        var orderId: String? = nil

        var date: Date? { GameWallet.date(createdAt) }
    }
    let entries: [Entry]
    let nextCursor: String?
}

/// An order the Game Service created and handed to the game as an opaque
/// token; the native confirmation sheet shows it before anything is spent.
nonisolated struct GameOrder: Codable, Sendable {
    let id: String
    /// `stake`, `ticket` or `item`.
    let kind: String
    let amount: Int
    /// What it is for, as the game service wrote it ("门票：周末赛").
    let title: String?
    let status: String?
}

nonisolated struct GameOrderConfirmation: Codable, Sendable {
    let status: String
    let orderId: String
}

/// What a conditional manifest request came back with.
nonisolated enum GameManifestFetch: Sendable {
    case fresh(GameRelease, raw: Data, etag: String?)
    case notModified
}

// MARK: - Calls

extension DiscourseClient {
    /// The current build for this client. Sent with the last `ETag` so an
    /// unchanged manifest costs a 304 (§4.1) — which this method reports as
    /// `.notModified` rather than as an error.
    func gameManifest(slug: String, channel: String = "stable", etag: String?) async throws -> GameManifestFetch {
        var headers: [String: String] = [:]
        if let etag { headers["If-None-Match"] = etag }
        do {
            let (data, response) = try await http.sendWithResponse(
                "GET", "api/v1/games/\(Self.pathEscape(slug))/manifest",
                query: [
                    URLQueryItem(name: "channel", value: channel),
                    URLQueryItem(name: "client", value: "ios"),
                    URLQueryItem(name: "clientVersion", value: DiscourseConfig.appVersion),
                ],
                headers: headers
            )
            let release = try NodelocJSON.decode(GameRelease.self, from: data)
            return .fresh(release, raw: data, etag: response.value(forHTTPHeaderField: "ETag"))
        } catch DiscourseError.badResponse(304, _, _) {
            return .notModified
        }
    }

    /// Trades the forum session for a game token. The forum credential never
    /// leaves native code; the game only ever sees this token.
    func gameToken(slug: String, build: Int) async throws -> GameTokenGrant {
        let data = try await send("POST", "api/v1/games/\(Self.pathEscape(slug))/token", json: [
            "client": "ios",
            "build": build,
        ])
        return try NodelocJSON.decode(GameTokenGrant.self, from: data)
    }

    func gamesConfig() async throws -> GamesConfig {
        try await get("api/v1/games/config")
    }

    /// Wallet routes: the doc names `gameWallet()`; the claim and deposit
    /// routes are this client's proposal for §9.4's `claimDaily`/`deposit`.
    func gameWallet() async throws -> GameWallet {
        try await get("api/v1/games/wallet")
    }

    func setGameSelfLimits(_ input: GameSelfLimitInput) async throws -> GameWallet {
        var body: [String: Any] = ["pause_days": input.pauseDays]
        body["stake_cap"] = input.stakeCap.map { $0 as Any } ?? NSNull()
        body["net_loss_cap"] = input.netLossCap.map { $0 as Any } ?? NSNull()
        let data = try await send("PUT", "api/v1/games/wallet/limits", json: body)
        return try NodelocJSON.decode(GameWallet.self, from: data)
    }

    /// 清除本游戏数据 (§10.5): the server-side cloud save and the game's
    /// grants (tokens, web refresh tokens) for this account. A server
    /// without the route answers 404, which is fine — nothing to clear.
    func clearGameData(slug: String) async throws {
        do {
            _ = try await send("DELETE", "api/v1/games/\(Self.pathEscape(slug))/data")
        } catch DiscourseError.badResponse(404, _, _) {
        }
    }

    func claimGameDaily() async throws -> GameDailyGrant {
        let data = try await send("POST", "api/v1/games/wallet/daily")
        return try NodelocJSON.decode(GameDailyGrant.self, from: data)
    }

    /// Moves `amount` community energy into the game wallet, one way. Only
    /// ever called after the reader confirmed the amount on a native sheet.
    func depositGameEnergy(amount: Int) async throws -> GameDeposit {
        let data = try await send("POST", "api/v1/games/wallet/deposit", json: ["amount": amount])
        return try NodelocJSON.decode(GameDeposit.self, from: data)
    }

    /// Moves `amount` withdrawable game energy back to community energy.
    /// Only ever called after the reader confirmed the amount on a native
    /// sheet; `key` makes a retry of the same confirmation count once.
    func withdrawGameEnergy(amount: Int, key: String) async throws -> GameWithdrawal {
        let data = try await send("POST", "api/v1/games/wallet/withdraw", json: ["amount": amount, "idempotency_key": key])
        return try NodelocJSON.decode(GameWithdrawal.self, from: data)
    }

    /// The game wallet's ledger. `game` is a slug (that game's entries plus
    /// the wallet-wide ones: deposits, withdrawals, free grants), or nil for
    /// every game.
    func gameWalletHistory(game: String?, kinds: [String] = [], cursor: String?, limit: Int = 20) async throws -> GameWalletHistory {
        var query = [URLQueryItem(name: "game", value: game ?? "all"), URLQueryItem(name: "limit", value: String(limit))]
        if let cursor, !cursor.isEmpty { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        if !kinds.isEmpty { query.append(URLQueryItem(name: "kinds", value: kinds.joined(separator: ","))) }
        return try await get("api/v1/games/wallet/history", query: query)
    }

    /// Looks up an order by the token the game passed in, so the sheet can show
    /// what is being paid for. Not in the doc's route table, which only lists
    /// the confirm call; the sheet can't be honest without it.
    func gameOrder(token: String) async throws -> GameOrder {
        try await get("api/v1/games/orders/lookup", query: [URLQueryItem(name: "token", value: token)])
    }

    func confirmGameOrder(id: String) async throws -> GameOrderConfirmation {
        let data = try await send("POST", "api/v1/games/orders/\(Self.pathEscape(id))/confirm")
        return try NodelocJSON.decode(GameOrderConfirmation.self, from: data)
    }

    /// Community energy, shown on the deposit sheet.
    func communityEnergyBalance() async throws -> Int {
        let balance: NLPointsBalance = try await get("api/v1/points")
        return balance.balance
    }
}
