//
//  TradeAPI.swift
//  nodeloc
//
//  担保交易 on a topic's first post (docs/specs/trade.md). Money is in cents
//  throughout, as the server keeps it.
//

import Foundation

nonisolated struct NLTrade: Decodable, Sendable, Equatable {
    nonisolated struct Offer: Decodable, Sendable, Equatable, Identifiable {
        let id: Int
        let user: String
        let unitPriceCents: Int
        let quantity: Int
        let note: String?
        /// `pending`, `accepted`, `rejected`, `withdrawn`, `declined`.
        let status: String
        /// Where the order an accepted offer made has got to; `closed` or
        /// `cancelled` when it was never paid.
        let orderStatus: String?
        let updatedAt: String?
    }
    let id: Int
    let postId: Int?
    let topicId: Int?
    /// `sell` or `buy`.
    let kind: String
    let title: String?
    let owner: String
    let unitPriceCents: Int
    let quantity: Int
    let sold: Int
    let remaining: Int
    let delivery: String?
    /// `open`, `sold_out`, `closed`.
    let status: String
    let feePercent: Int?
    /// A sale whose seller doesn't bear the fee: the buyer pays `feePercent`
    /// on top of the goods. Missing means the seller does.
    let sellerPaysFee: Bool?
    /// When the limited-time fee ends, while one is on.
    let feePromoEndsAt: String?
    let allowBargain: Bool?
    let bargainPayHours: Int?
    let offers: [Offer]
    /// The reader's own orders on it, when signed in.
    let myOrders: Int?
    /// Which payment channels work right now (`alipay`, `usdt`).
    let payTypes: [String: Bool]?

    var isSell: Bool { kind == "sell" }
    var isOpen: Bool { status == "open" }
    var buyerPaysFee: Bool { isSell && sellerPaysFee == false }

    /// The fee the buyer adds to goods worth this much: none unless the
    /// seller left it to them.
    func buyerFee(onGoods cents: Int) -> Int {
        buyerPaysFee ? TradeMoney.fee(on: cents, percent: feePercent ?? 0) : 0
    }
}

/// Money in a trade: whole cents, never floating point.
nonisolated enum TradeMoney {
    /// What the server takes for one item: ¥1 to ¥100,000.
    static let unitRange = 100...10_000_000
    static let quantityRange = 1...10_000

    /// The cents in an amount typed in yuan, or nil when it isn't one. Takes a
    /// comma for the decimal point, as some keyboards have only that; a third
    /// decimal, a sign or a second separator is refused rather than rounded.
    static func cents(from text: String) -> Int? {
        let plain = (text.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        let parts = plain.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2, let whole = parts.first, !whole.isEmpty, whole.count <= 9,
              plain.allSatisfy({ $0 == "." || ("0"..."9").contains($0) }),
              parts.count == 1 || (1...2).contains(parts[1].count),
              let value = Decimal(string: plain, locale: Locale(identifier: "en_US_POSIX"))
        else { return nil }
        return NSDecimalNumber(decimal: value * 100).intValue
    }

    /// 1250 → "12.50", 1200 → "12": what goes back into a price field.
    static func plain(_ cents: Int) -> String {
        let rest = cents % 100
        return rest == 0 ? "\(cents / 100)" : "\(cents / 100).\(rest < 10 ? "0" : "")\(rest)"
    }

    static func yuan(_ cents: Int) -> String { "¥" + plain(cents) }

    /// The server's `feeOf`: rounded up to a cent, never more than the goods.
    static func fee(on cents: Int, percent: Int) -> Int {
        guard cents > 0, percent > 0 else { return 0 }
        return min(cents, (cents * percent + 99) / 100)
    }
}

/// A trade being written: the composer's 交易, or an edit of one.
nonisolated struct TradeDraft: Equatable, Sendable {
    /// The web's three; saved as text, so they are the same words for everyone.
    static let deliveryPresets = ["自动发货", "手动发货", "线下交付"]
    static let deliveryLimit = 200

    var isSell = true
    /// 单价, in yuan as typed.
    var price = ""
    /// 求购's 预算 per item, in yuan as typed; empty is 不限.
    var budget = ""
    var quantity = "1"
    var delivery = "手动发货"
    var allowBargain = true
    var sellerPaysFee = true

    init() {}

    init(_ trade: NLTrade) {
        isSell = trade.isSell
        let amount = trade.unitPriceCents > 0 ? TradeMoney.plain(trade.unitPriceCents) : ""
        if trade.isSell { price = amount } else { budget = amount }
        quantity = "\(trade.quantity)"
        delivery = trade.delivery ?? ""
        allowBargain = trade.allowBargain ?? true
        sellerPaysFee = trade.sellerPaysFee ?? true
    }

    /// Cents per item; 0 is a want without a budget, nil an amount that isn't one.
    var unitCents: Int? {
        let text = isSell ? price : budget
        if !isSell, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return 0 }
        return TradeMoney.cents(from: text)
    }

    var count: Int? {
        Int(quantity.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { TradeMoney.quantityRange.contains($0) ? $0 : nil }
    }

    private var trimmedDelivery: String { delivery.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Why the server would refuse it, checked before the topic is posted.
    var validationError: String? {
        guard let cents = unitCents else {
            return isSell ? AppString("单价至少 1 元，最多两位小数") : AppString("预算填金额（元，最多两位小数），不填是不限")
        }
        if isSell, !TradeMoney.unitRange.contains(cents) {
            return cents < TradeMoney.unitRange.lowerBound ? AppString("单价至少 1 元，最多两位小数") : AppString("单价最多 10 万元")
        }
        if !isSell, cents != 0, !TradeMoney.unitRange.contains(cents) {
            return AppString("预算要在 1 元到 10 万元之间，不填是不限")
        }
        if count == nil { return AppString("数量要在 1 到 10000 之间") }
        if isSell, trimmedDelivery.unicodeScalars.count > Self.deliveryLimit { return AppString("交付方式最多 200 个字") }
        return nil
    }

    /// The request body, the same for publishing and editing.
    var body: [String: Any] {
        var body: [String: Any] = [
            "kind": isSell ? "sell" : "buy",
            "unit_price_cents": unitCents ?? 0,
            "quantity": count ?? 1,
        ]
        if isSell {
            body["delivery"] = trimmedDelivery
            body["allow_bargain"] = allowBargain
            body["seller_pays_fee"] = sellerPaysFee
        }
        return body
    }
}

/// The part of `GET /api/v1/permissions` a seller needs: what each tier pays
/// when a sale completes, and which column is the reader's.
nonisolated struct NLTierFees: Decodable, Sendable {
    nonisolated struct Table: Decodable, Sendable {
        nonisolated struct Row: Decodable, Sendable {
            nonisolated struct Cell: Decodable, Sendable {
                let kind: String
                let n: Int?
            }
            let key: String?
            let cells: [Cell]?
        }
        let mine: Int?
        let rows: [Row]
    }
    let tiers: Table

    /// 成交手续费 for the reader's own tier; nil for a guest.
    var myTradeFeePercent: Int? {
        guard let mine = tiers.mine,
              let cells = tiers.rows.first(where: { $0.key == "trade-fee" })?.cells,
              cells.indices.contains(mine), cells[mine].kind == "percent" else { return nil }
        return cells[mine].n
    }
}

nonisolated struct NLTradeOrderCreated: Decodable, Sendable {
    nonisolated struct Order: Decodable, Sendable {
        let id: Int
        let amountCents: Int
        let quantity: Int?
        let status: String?
        let paymentNumber: String?
        let payBy: String?
    }
    let order: Order
}

/// What the gateway answered: a page to jump to, or details to show.
nonisolated struct NLPaymentStart: Decodable, Sendable {
    let payType: String?
    let payInfo: String?
}

extension DiscourseClient {
    func postTrade(postID: Int) async throws -> NLTrade {
        struct Envelope: Decodable { let trade: NLTrade }
        let envelope: Envelope = try await get("api/v1/posts/\(postID)/trade")
        return envelope.trade
    }

    /// Hangs a trade on the reader's own topic, by its first post.
    @discardableResult
    func createTrade(postID: Int, draft: TradeDraft) async throws -> Data {
        try await send("POST", "api/v1/posts/\(postID)/trade", json: draft.body)
    }

    /// Changing the price, or turning bargaining off, voids the offers waiting.
    @discardableResult
    func updateTrade(tradeID: Int, draft: TradeDraft) async throws -> Data {
        try await send("PATCH", "api/v1/trades/\(tradeID)", json: draft.body)
    }

    func tierFees() async throws -> NLTierFees {
        try await get("api/v1/permissions")
    }

    /// 下单. The idempotency key keeps a double tap to one order.
    func placeTradeOrder(tradeID: Int, quantity: Int, idempotencyKey: String) async throws -> NLTradeOrderCreated {
        let data = try await send(
            "POST", "api/v1/trades/\(tradeID)/orders",
            json: ["quantity": quantity],
            headers: ["Idempotency-Key": idempotencyKey]
        )
        return try NodelocJSON.decode(NLTradeOrderCreated.self, from: data)
    }

    /// Starts paying an order's 付款单 through `alipay` or `usdt`.
    func startTradePayment(paymentNumber: String, payType: String) async throws -> NLPaymentStart {
        let data = try await send(
            "POST", "api/v1/promo/orders/\(Self.pathEscape(paymentNumber))/pay",
            json: ["pay_type": payType]
        )
        return try NodelocJSON.decode(NLPaymentStart.self, from: data)
    }

    /// 砍价 on a sale, 报价 on a want.
    @discardableResult
    func makeTradeOffer(tradeID: Int, unitPriceCents: Int, quantity: Int, note: String) async throws -> Data {
        try await send("POST", "api/v1/trades/\(tradeID)/offers", json: [
            "unit_price_cents": unitPriceCents,
            "quantity": quantity,
            "note": note,
        ])
    }

    @discardableResult
    func withdrawTradeOffer(offerID: Int) async throws -> Data {
        try await send("DELETE", "api/v1/trade-offers/\(offerID)")
    }

    @discardableResult
    func rejectTradeOffer(offerID: Int) async throws -> Data {
        try await send("POST", "api/v1/trade-offers/\(offerID)/reject")
    }

    /// The owner accepts: a pending order is created for the buyer, who on a
    /// 求购 is the owner and pays it next.
    @discardableResult
    func acceptTradeOffer(offerID: Int, idempotencyKey: String) async throws -> NLTradeOrderCreated {
        let data = try await send("POST", "api/v1/trade-offers/\(offerID)/accept", headers: ["Idempotency-Key": idempotencyKey])
        return try NodelocJSON.decode(NLTradeOrderCreated.self, from: data)
    }

    /// 下架.
    @discardableResult
    func closeTrade(tradeID: Int) async throws -> Data {
        try await send("POST", "api/v1/trades/\(tradeID)/close")
    }
}
