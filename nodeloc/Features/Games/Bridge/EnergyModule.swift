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

@MainActor
final class GameEnergyModule: GameBridgeModule {
    weak var session: GameSession?

    init(session: GameSession) {
        self.session = session
    }

    let methods: Set<String> = ["energy.getWallet", "energy.claimDaily", "energy.deposit", "energy.requestPayment"]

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
            default:
                throw GameBridgeError(.notSupported, method)
            }
        } catch {
            throw GameBridgeError.from(error)
        }
    }

    static func json(_ wallet: GameWallet) -> [String: Any] {
        [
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
    }
}
