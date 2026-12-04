//
//  EnergyModule.swift
//  nodeloc
//
//  `game.energy.*` (docs/game-container-design.md §6.4, §9.4). The game can
//  read the game wallet and its history and claim the daily free grant;
//  anything that moves energy — community energy in, withdrawable game energy
//  back out, paying an order the game service created — opens a sheet the app
//  draws above the web view, which the game can neither fake nor cover, and
//  the server call is made with the forum credential from native code after
//  the reader confirms. The amount is always picked on the sheet.
//

import Foundation

/// An order waiting on the reader, shown by `GamePaymentSheet`.
struct GamePaymentPrompt: Identifiable {
    let id = UUID()
    let order: GameOrder
    /// Game wallet balance, when it could be read.
    let balance: Int?
}

/// The deposit sheet's numbers. The amount is picked there, never by the game.
struct GameDepositPrompt: Identifiable {
    let id = UUID()
    let walletBalance: Int
    let communityBalance: Int
    /// What today's cap still allows.
    let remainingToday: Int

    var maximum: Int { max(0, min(communityBalance, remainingToday)) }
}

/// 兑回: withdrawable game energy back to community energy. The amount is
/// picked on the sheet, never by the game.
struct GameWithdrawPrompt: Identifiable {
    let id = UUID()
    let walletBalance: Int
    let withdrawable: Int
    /// What today's cap still allows.
    let remainingToday: Int
    let minimum: Int
    /// Days withdrawn energy can't be sent to anyone else.
    let lockDays: Int
    /// The game, for the history link.
    let slug: String

    var maximum: Int { max(0, min(withdrawable, remainingToday)) }
}

/// §9.4: before sitting at a staked table — the base stake, the most one hand
/// can cost, and what today's limits still allow.
struct GameStakePrompt: Identifiable {
    let id = UUID()
    let base: Int
    /// The most one hand can lose (base × the table's cap multiple, at most
    /// the platform's single-hand cap).
    let cap: Int
    let title: String?
    let wallet: GameWallet?

    var remainingStake: Int? { wallet.map { max(0, $0.limits.stakeCap - $0.limits.stakeToday) } }
    var remainingLoss: Int? { wallet.map { max(0, $0.limits.netLossCap - $0.limits.netLossToday) } }
    /// Whether today's limits already rule the table out; the server would
    /// refuse the seat anyway.
    var blocked: Bool { isOverLimits || isShortOfBalance || wallet?.isPaused == true }
    var isOverLimits: Bool { (remainingStake ?? .max) < base || (remainingLoss ?? .max) <= 0 }
    /// The seat holds the most one hand can lose.
    var isShortOfBalance: Bool { (wallet?.balance ?? .max) < cap }
}

@MainActor
final class GameEnergyModule: GameBridgeModule {
    weak var session: GameSession?

    init(session: GameSession) {
        self.session = session
    }

    let methods: Set<String> = [
        "energy.getWallet", "energy.getHistory", "energy.claimDaily", "energy.deposit", "energy.withdraw",
        "energy.requestPayment", "energy.confirmStake",
    ]

    func handle(_ method: String, params: GameBridgeParams) async throws -> Any? {
        guard let session else { throw GameBridgeError(.internal, "closed") }
        let backend = session.backend
        do {
            switch method {
            case "energy.getWallet":
                return Self.json(try await backend.wallet())
            case "energy.getHistory":
                // This game's entries and the wallet's own unless the game asks for all of them.
                let all = params.bool("allGames") ?? false
                let limit = min(max(params.int("limit") ?? 20, 1), 50)
                let kinds = (params.raw["kinds"] as? [Any])?.compactMap { $0 as? String } ?? []
                let page = try await backend.history(
                    game: all ? nil : session.slug, kinds: kinds, cursor: params.optionalString("cursor"), limit: limit
                )
                return Self.json(page)
            case "energy.withdraw":
                let current = try await backend.wallet()
                guard current.limits.withdrawEnabled == true else {
                    throw GameBridgeError(.notSupported, "withdraw is off")
                }
                let remaining = current.remaining?.withdraw
                    ?? max(0, (current.limits.withdrawCap ?? 0) - (current.limits.withdrawToday ?? 0))
                let prompt = GameWithdrawPrompt(
                    walletBalance: current.balance,
                    withdrawable: current.withdrawable ?? 0,
                    remainingToday: remaining,
                    minimum: max(current.limits.withdrawMin ?? 1, 1),
                    lockDays: current.limits.withdrawLockDays ?? 0,
                    slug: session.slug
                )
                guard let amount = try await session.askWithdraw(prompt), amount > 0 else {
                    throw GameBridgeError(.userCancelled)
                }
                let result = try await backend.withdraw(amount: amount, key: UUID().uuidString)
                session.showToast(AppString("已兑回 \(result.withdrawn) 社区能量"))
                return ["withdrawn": result.withdrawn, "balance": result.balance, "withdrawable": result.withdrawable]
            case "energy.claimDaily":
                let grant = try await backend.claimDaily()
                return ["granted": grant.granted, "balance": grant.balance]
            case "energy.deposit":
                async let wallet = backend.wallet()
                async let community = backend.communityBalance()
                let (current, available) = try await (wallet, community)
                let prompt = GameDepositPrompt(
                    walletBalance: current.balance,
                    communityBalance: available,
                    remainingToday: current.limits.depositCap - current.limits.depositToday
                )
                guard let amount = try await session.askDeposit(prompt), amount > 0 else {
                    throw GameBridgeError(.userCancelled)
                }
                let result = try await backend.deposit(amount: amount)
                session.showToast(AppString("已兑入 \(result.deposited) 游戏能量"))
                return ["deposited": result.deposited, "balance": result.balance]
            case "energy.requestPayment":
                let token = try params.string("orderToken")
                let order = try await backend.order(token: token)
                let balance = try? await backend.wallet().balance
                guard try await session.askPayment(GamePaymentPrompt(order: order, balance: balance)) else {
                    throw GameBridgeError(.userCancelled)
                }
                let confirmed = try await backend.confirmOrder(id: order.id)
                return ["status": confirmed.status, "orderId": confirmed.orderId]
            case "energy.confirmStake":
                guard let base = params.int("base") else { throw GameBridgeError.invalid("base") }
                let cap = params.int("cap") ?? base
                guard base > 0, cap >= base, cap <= 1_000_000 else { throw GameBridgeError.invalid("base/cap") }
                // 「本次游戏同一底注不再确认」
                if session.rememberedStakes.contains(base) { return ["confirmed": true, "remembered": true] }
                let wallet = try? await backend.wallet()
                let prompt = GameStakePrompt(
                    base: base, cap: cap,
                    title: params.optionalString("title").map { String($0.prefix(40)) },
                    wallet: wallet
                )
                guard let remember = try await session.askStake(prompt) else {
                    throw GameBridgeError(.userCancelled)
                }
                if remember { session.rememberedStakes.insert(base) }
                return ["confirmed": true, "remembered": false]
            default:
                throw GameBridgeError(.notSupported, method)
            }
        } catch {
            throw GameBridgeError.from(error)
        }
    }

    static func json(_ wallet: GameWallet) -> [String: Any] {
        var limits: [String: Any] = [
            "stakeToday": wallet.limits.stakeToday,
            "stakeCap": wallet.limits.stakeCap,
            "netLossToday": wallet.limits.netLossToday,
            "netLossCap": wallet.limits.netLossCap,
            "depositToday": wallet.limits.depositToday,
            "depositCap": wallet.limits.depositCap,
        ]
        limits.merge(compact([
            "withdrawToday": wallet.limits.withdrawToday,
            "withdrawCap": wallet.limits.withdrawCap,
            "withdrawMin": wallet.limits.withdrawMin,
            "withdrawLockDays": wallet.limits.withdrawLockDays,
        ])) { $1 }
        if let enabled = wallet.limits.withdrawEnabled { limits["withdrawEnabled"] = enabled }
        var json: [String: Any] = [
            "balance": wallet.balance,
            "dailyFreeClaimable": wallet.dailyFreeClaimable,
            "limits": limits,
        ]
        if let withdrawable = wallet.withdrawable { json["withdrawable"] = withdrawable }
        if let r = wallet.remaining {
            json["remaining"] = compact(["stake": r.stake, "netLoss": r.netLoss, "deposit": r.deposit, "withdraw": r.withdraw])
        }
        if let paused = wallet.pausedUntilDate, paused > .now {
            json["pausedUntil"] = paused.timeIntervalSince1970 * 1000
        }
        return json
    }

    static func json(_ page: GameWalletHistory) -> [String: Any] {
        let entries: [[String: Any]] = page.entries.map { e in
            var row: [String: Any] = [
                "id": e.id, "createdAt": e.createdAt, "kind": e.kind, "label": e.label,
                "amount": e.amount, "balanceAfter": e.balanceAfter,
                "withdrawableDelta": e.withdrawableDelta ?? 0,
                "withdrawableAfter": e.withdrawableAfter.map { $0 as Any } ?? NSNull(),
                "game": e.game.map { ["slug": $0.slug, "name": $0.name] as Any } ?? NSNull(),
            ]
            if let room = e.roomId { row["roomId"] = room }
            if let order = e.orderId { row["orderId"] = order }
            return row
        }
        return ["entries": entries, "nextCursor": page.nextCursor.map { $0 as Any } ?? NSNull()]
    }

    private static func compact(_ values: [String: Int?]) -> [String: Any] {
        values.compactMapValues { $0 }
    }
}
