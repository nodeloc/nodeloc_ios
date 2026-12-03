//
//  EnergyModule.swift
//  nodeloc
//
//  `game.energy.*` (docs/game-container-design.md §6.4, §9.4). The game can
//  read the one-way game wallet and claim the daily free grant; anything that
//  spends — moving community energy in, paying an order the game service
//  created — opens a sheet the app draws above the web view, which the game
//  can neither fake nor cover, and the server call is made with the forum
//  credential from native code after the reader confirms.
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
        "energy.getWallet", "energy.claimDaily", "energy.deposit", "energy.requestPayment", "energy.confirmStake",
    ]

    func handle(_ method: String, params: GameBridgeParams) async throws -> Any? {
        guard let session else { throw GameBridgeError(.internal, "closed") }
        let backend = session.backend
        do {
            switch method {
            case "energy.getWallet":
                return Self.json(try await backend.wallet())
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
        var json: [String: Any] = [
            "balance": wallet.balance,
            "dailyFreeClaimable": wallet.dailyFreeClaimable,
            "limits": [
                "stakeToday": wallet.limits.stakeToday,
                "stakeCap": wallet.limits.stakeCap,
                "netLossToday": wallet.limits.netLossToday,
                "netLossCap": wallet.limits.netLossCap,
                "depositToday": wallet.limits.depositToday,
                "depositCap": wallet.limits.depositCap,
            ],
        ]
        if let paused = wallet.pausedUntilDate, paused > .now {
            json["pausedUntil"] = paused.timeIntervalSince1970 * 1000
        }
        return json
    }
}
