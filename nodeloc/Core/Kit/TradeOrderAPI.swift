//
//  TradeOrderAPI.swift
//  nodeloc
//
//  One 担保交易 order and the reader's lists of them (docs/specs/trade.md):
//  what the server sends, and how the web words each state. What a reader may
//  do to an order is the server's own `actions`, never worked out here.
//

import Foundation

nonisolated struct NLTradeOrder: Decodable, Sendable, Identifiable, Equatable {
    nonisolated struct Image: Decodable, Sendable, Identifiable, Equatable {
        let id: Int
        let url: String
    }

    nonisolated struct Dispute: Decodable, Sendable, Equatable {
        /// `buyer` or `seller`.
        let openedBy: String
        /// Where the order was, and goes back to when it is withdrawn.
        let fromStatus: String?
        let reason: String?
        /// The other side's account.
        let response: String?
        let respondedAt: String?
        /// What the side that asked added afterwards.
        let supplement: String?
        let supplementedAt: String?
        let images: [Image]?
        let responseImages: [Image]?
        let createdAt: String?
        /// `seller`, `buyer` or `split`.
        let outcome: String?
        let note: String?
        let resolvedAt: String?
    }

    nonisolated struct Refund: Decodable, Sendable, Equatable {
        let amountCents: Int
        /// `pending`, `done`, `manual`, `resolved`.
        let status: String
        let doneAt: String?
    }

    let id: Int
    let topicId: Int?
    let title: String
    /// `sell` or `buy`.
    let tradeKind: String?
    /// A sale agreed below its price.
    let bargain: Bool?
    /// The reader's side: `buyer`, `seller`, or `staff` who settle disputes.
    let role: String?
    let buyer: String?
    let seller: String?
    let buyerAvatar: String?
    let sellerAvatar: String?
    let quantity: Int?
    let unitPriceCents: Int?
    /// The goods.
    let amountCents: Int?
    let buyerPaysFee: Bool?
    /// The fee the buyer pays on top, and the goods and it together.
    let buyerFeeCents: Int?
    let totalCents: Int?
    let feePercent: Int?
    let disputeFeePercent: Int?
    let status: String
    /// Sent to the buyer only.
    let paymentNumber: String?
    let payBy: String?
    let deliveryInfo: String?
    let shipBy: String?
    let confirmBy: String?
    let createdAt: String?
    let paidAt: String?
    let shippedAt: String?
    let completedAt: String?
    let cancelledAt: String?
    /// `buyer`, `seller` or `timeout`.
    let closedBy: String?
    let cancelReason: String?
    let feeCents: Int?
    let payoutCents: Int?
    let refundCents: Int?
    let refunds: [Refund]?
    let dispute: Dispute?
    let actions: [String]?
    /// Waiting for the reader.
    let todo: Bool?
}

nonisolated enum TradeOrderAction: String, CaseIterable, Sendable, Identifiable {
    case pay, ship, confirm, respond, remind, cancel, dispute
    case withdrawDispute = "withdraw_dispute"

    var id: String { rawValue }
    /// The step the order is waiting for, as opposed to a way out of it.
    var isPrimary: Bool { [.pay, .ship, .confirm, .respond].contains(self) }
}

// MARK: - How an order reads

extension NLTradeOrder {
    nonisolated enum Tone: Sendable { case neutral, green, blue, amber, red }
    nonisolated struct Notice: Sendable, Equatable {
        let text: String
        let tone: Tone
        /// The deadline to count down to, when it is the reader's own.
        var until: Date?
    }
    nonisolated struct Fact: Sendable, Equatable {
        let label: String
        let value: String
    }
    nonisolated struct Event: Sendable, Equatable {
        let at: Date
        let title: String
    }
    nonisolated struct Step: Sendable, Equatable {
        nonisolated enum State: Sendable { case done, current, waiting, disputed }
        let title: String
        let state: State
    }

    nonisolated var isBuyer: Bool { role == "buyer" }
    nonisolated var isSeller: Bool { role == "seller" }
    nonisolated var goodsCents: Int { amountCents ?? 0 }
    /// What the buyer pays or paid.
    nonisolated var paidCents: Int {
        if let totalCents, totalCents > 0 { return totalCents }
        return goodsCents + (buyerFeeCents ?? 0)
    }
    nonisolated var otherName: String? { isSeller ? buyer : seller }
    nonisolated var otherAvatar: String? { isSeller ? buyerAvatar : sellerAvatar }

    /// What the reader can do now, the main step first. Staff settle disputes
    /// on the web's admin pages, so nothing is offered to them here.
    nonisolated var availableActions: [TradeOrderAction] {
        guard isBuyer || isSeller else { return [] }
        let known = (actions ?? []).compactMap(TradeOrderAction.init)
        return known.filter(\.isPrimary) + known.filter { !$0.isPrimary }
    }

    /// The dispute is one the reader asked for.
    nonisolated var disputeIsMine: Bool { dispute != nil && dispute?.openedBy == role }

    nonisolated static func statusTitle(_ status: String) -> String {
        switch status {
        case "pending_payment": AppString("待付款")
        case "paid": AppString("待发货")
        case "shipped": AppString("待收货")
        case "completed": AppString("已完成")
        case "closed": AppString("已关闭")
        case "cancelled": AppString("已取消")
        case "disputed": AppString("纠纷处理中")
        case "resolved": AppString("纠纷已处理")
        default: status
        }
    }

    nonisolated var statusTone: Tone {
        switch status {
        case "pending_payment", "paid": .amber
        case "shipped": .blue
        case "completed": .green
        case "disputed": .red
        default: .neutral
        }
    }

    nonisolated static func refundTitle(_ status: String) -> String {
        switch status {
        case "pending": AppString("原路退款中")
        case "done": AppString("已原路退回")
        case "manual": AppString("等平台线下退款")
        case "resolved": AppString("平台已线下退还")
        default: status
        }
    }

    nonisolated static func outcomeTitle(_ outcome: String) -> String {
        switch outcome {
        case "seller": AppString("全额给卖家")
        case "buyer": AppString("全额退给买家")
        case "split": AppString("按比例分")
        default: outcome
        }
    }

    /// 9月3日 14:05, with the year when it isn't this one.
    static func moment(_ date: Date) -> String {
        let sameYear = Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year)
        return DiscourseFormat.cachedFormatter(locale: AppLanguage.resolved.locale, template: sameYear ? "MdHm" : "yMdHm").string(from: date)
    }

    nonisolated static func remaining(until: Date, now: Date = Date()) -> String {
        let minutes = Int((until.timeIntervalSince(now) / 60).rounded(.up))
        if minutes <= 0 { return AppString("已过期限") }
        if minutes < 60 { return AppString("还剩 \(minutes) 分钟") }
        let hours = minutes / 60
        if hours < 24 {
            return minutes % 60 == 0 ? AppString("还剩 \(hours) 小时") : AppString("还剩 \(hours) 小时 \(minutes % 60) 分钟")
        }
        return hours % 24 == 0 ? AppString("还剩 \(hours / 24) 天") : AppString("还剩 \(hours / 24) 天 \(hours % 24) 小时")
    }

    /// The money rows: goods, the fee and who bears it, and what the order
    /// comes to for the reader.
    nonisolated var facts: [Fact] {
        let yuan = TradeMoney.yuan
        let percent = feePercent ?? 0
        var rows = [
            Fact(label: AppString("数量 × 单价"), value: AppString("\(quantity ?? 1) 件 × \(yuan(unitPriceCents ?? 0))")),
            Fact(label: isSeller ? AppString("货款") : AppString("订单金额"), value: yuan(goodsCents)),
        ]
        switch status {
        case "resolved":
            rows.append(Fact(label: AppString("退给买家"), value: yuan(refundCents ?? 0)))
            rows.append(Fact(label: AppString("给卖家"), value: yuan(payoutCents ?? 0)))
            rows.append(Fact(label: AppString("纠纷手续费 \(disputeFeePercent ?? 0)%"), value: yuan(feeCents ?? 0)))
            return rows
        case "cancelled":
            let refunded = refundCents ?? 0
            rows.append(Fact(label: AppString("退款"), value: yuan(refunded > 0 ? refunded : paidCents)))
            rows.append(Fact(label: AppString("手续费"), value: AppString("不收取")))
            return rows
        case "closed":
            rows.append(Fact(label: AppString("付款"), value: AppString("没有付款")))
            rows.append(Fact(label: AppString("手续费"), value: AppString("不收取")))
            return rows
        default: break
        }
        let feeLabel = AppString("手续费 \(percent)%")
        if isSeller {
            let done = status == "completed"
            let fee = buyerPaysFee == true ? 0 : (done ? feeCents ?? 0 : TradeMoney.fee(on: goodsCents, percent: percent))
            rows.append(Fact(label: feeLabel, value: buyerPaysFee == true ? AppString("买家另付") : "−" + yuan(fee)))
            rows.append(Fact(
                label: done ? AppString("已到账") : AppString("预计到账"),
                value: status == "disputed" ? AppString("等平台处理") : yuan(done ? payoutCents ?? 0 : goodsCents - fee)
            ))
        } else {
            rows.append(Fact(label: feeLabel, value: buyerPaysFee == true ? "+" + yuan(buyerFeeCents ?? 0) : AppString("卖家承担")))
            let label = status == "pending_payment" ? AppString("你需支付") : isBuyer ? AppString("已支付") : AppString("买家已付")
            rows.append(Fact(label: label, value: yuan(paidCents)))
        }
        return rows
    }

    /// How an order that ended without a sale ended.
    private var ending: String {
        let text: String
        if status == "closed" {
            text = closedBy == "timeout" ? AppString("付款期限已过，订单已关闭")
                : isBuyer ? AppString("你取消了订单") : AppString("买家取消了订单")
        } else if closedBy == "timeout" {
            text = AppString("卖家超时没发货，已自动全额退款")
        } else if closedBy == "seller" {
            text = isSeller ? AppString("你取消了订单，已全额退款") : AppString("卖家取消了订单，已全额退款")
        } else {
            text = isBuyer ? AppString("你取消了订单，已全额退款") : AppString("买家取消了订单，已全额退款")
        }
        guard let cancelReason, !cancelReason.isEmpty else { return text }
        return AppString("\(text)：\(cancelReason)")
    }

    /// What has to happen by when, and what happens if it doesn't.
    var notice: Notice? {
        switch status {
        case "pending_payment":
            guard let by = DiscourseFormat.date(payBy) else { return nil }
            return isBuyer
                ? Notice(text: AppString("请在 \(Self.moment(by)) 前付款，过期订单自动关闭"), tone: .amber, until: by)
                : Notice(text: AppString("等待买家在 \(Self.moment(by)) 前付款"), tone: .neutral)
        case "paid":
            guard let by = DiscourseFormat.date(shipBy) else { return nil }
            return isSeller
                ? Notice(text: AppString("请在 \(Self.moment(by)) 前发货，超时将自动全额退款给买家"), tone: .amber, until: by)
                : Notice(text: AppString("卖家需在 \(Self.moment(by)) 前发货，超时自动全额退款"), tone: .neutral)
        case "shipped":
            guard let by = DiscourseFormat.date(confirmBy) else { return nil }
            return isBuyer
                ? Notice(text: AppString("确认没问题再点「确认收货」。\(Self.moment(by)) 后将自动确认，有问题请在此之前申请平台介入"), tone: .blue, until: by)
                : Notice(text: AppString("买家确认收货后结算到余额，\(Self.moment(by)) 自动确认"), tone: .neutral)
        case "disputed":
            let frozen = AppString("平台处理中，处理之前订单不会自动结算或退款")
            guard availableActions.contains(.respond) else { return Notice(text: frozen, tone: .red) }
            if disputeIsMine { return Notice(text: AppString("平台处理中，处理之前订单不会自动结算或退款。可以补充说明或证据"), tone: .red) }
            return Notice(
                text: dispute?.response?.isEmpty == false
                    ? AppString("平台处理中，处理之前订单不会自动结算或退款。你的说明和证据在处理之前都可以改")
                    : AppString("对方申请了平台介入，请补充你这边的说明或证据。处理之前订单不会自动结算或退款"),
                tone: .red
            )
        case "closed", "cancelled":
            return Notice(text: ending, tone: .neutral)
        default:
            return nil
        }
    }

    /// 下单 → 付款 → 发货 → 收货 → 结算; none for an order that was called off.
    nonisolated var steps: [Step] {
        let reached: Int
        switch status {
        case "pending_payment": reached = 1
        case "paid": reached = 2
        case "shipped": reached = 3
        case "disputed": reached = shippedAt == nil ? 2 : 3
        case "completed", "resolved": reached = 5
        default: return []
        }
        let titles = [AppString("下单"), AppString("付款"), AppString("发货"), AppString("收货"), AppString("结算")]
        return titles.enumerated().map { index, title in
            if index < reached { return Step(title: title, state: .done) }
            guard index == reached else { return Step(title: title, state: .waiting) }
            return status == "disputed" ? Step(title: AppString("纠纷中"), state: .disputed) : Step(title: title, state: .current)
        }
    }

    /// What the order has been through, latest first.
    var timeline: [Event] {
        var events: [Event] = []
        func add(_ at: String?, _ title: String) {
            if let date = DiscourseFormat.date(at) { events.append(Event(at: date, title: title)) }
        }
        if tradeKind == "buy" {
            add(createdAt, isBuyer ? AppString("你选中报价，下单") : AppString("求购人选中报价，下单"))
        } else if bargain == true {
            add(createdAt, isSeller ? AppString("你同意砍价，生成订单") : AppString("卖家同意砍价，生成订单"))
        } else {
            add(createdAt, isBuyer ? AppString("你下单") : AppString("买家下单"))
        }
        add(paidAt, isBuyer ? AppString("你付款，钱由平台代收") : AppString("买家付款，钱由平台代收"))
        add(shippedAt, isSeller ? AppString("你发货") : AppString("卖家发货"))
        if let dispute {
            let byBuyer = dispute.openedBy == "buyer"
            func added(byBuyer: Bool) -> String {
                byBuyer ? (isBuyer ? AppString("你补充了说明") : AppString("买家补充了说明"))
                    : (isSeller ? AppString("你补充了说明") : AppString("卖家补充了说明"))
            }
            add(dispute.createdAt, disputeIsMine ? AppString("你申请平台介入") : byBuyer ? AppString("买家申请平台介入") : AppString("卖家申请平台介入"))
            add(dispute.supplementedAt, added(byBuyer: byBuyer))
            add(dispute.respondedAt, added(byBuyer: !byBuyer))
            add(dispute.resolvedAt, AppString("平台处理：\(Self.outcomeTitle(dispute.outcome ?? ""))"))
        }
        if status == "completed" {
            let payout = TradeMoney.yuan(payoutCents ?? 0)
            add(completedAt, closedBy == "timeout" ? AppString("确认期限已过，自动结算给卖家")
                : isSeller && buyerPaysFee == true ? AppString("买家确认收货，\(payout) 记入余额（手续费由买家另付）")
                : isSeller ? AppString("买家确认收货，扣除手续费 \(TradeMoney.yuan(feeCents ?? 0)) 后 \(payout) 记入余额")
                : isBuyer ? AppString("你确认收货，交易完成") : AppString("买家确认收货，交易完成"))
        }
        if status == "closed" || status == "cancelled" { add(cancelledAt, ending) }
        for refund in refunds ?? [] {
            let amount = TradeMoney.yuan(refund.amountCents)
            add(refund.doneAt, refund.status == "done" ? AppString("平台已原路退还 \(amount)") : AppString("平台已线下退还 \(amount)"))
        }
        // Stable: two at the same moment keep the later step on top.
        return events.enumerated()
            .sorted { $0.element.at == $1.element.at ? $0.offset > $1.offset : $0.element.at > $1.element.at }
            .map(\.element)
    }
}

// MARK: - What an action sends

/// A reason picked from a list. The Chinese words are what is saved, so both
/// sides and the staff read the same ones.
nonisolated struct TradeReason: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    static let other = "其他"

    static func cancel(seller: Bool) -> [TradeReason] {
        seller
            ? [TradeReason(id: "库存没了", title: AppString("库存没了")),
               TradeReason(id: "价格标错了", title: AppString("价格标错了")),
               TradeReason(id: "买家要求取消", title: AppString("买家要求取消")),
               TradeReason(id: other, title: AppString("其他"))]
            : [TradeReason(id: "拍错了 / 不想要了", title: AppString("拍错了 / 不想要了")),
               TradeReason(id: "卖家要求取消", title: AppString("卖家要求取消")),
               TradeReason(id: other, title: AppString("其他"))]
    }

    static var dispute: [TradeReason] {
        [TradeReason(id: "没收到货", title: AppString("没收到货")),
         TradeReason(id: "与帖子描述不符", title: AppString("与帖子描述不符")),
         TradeReason(id: "货有问题 / 不能用", title: AppString("货有问题 / 不能用")),
         TradeReason(id: other, title: AppString("其他"))]
    }
}

/// The form behind an order's action, with the server's limits.
nonisolated struct TradeOrderForm: Equatable, Sendable {
    static let deliveryLimit = 2000
    static let detailLimit = 900
    static let responseLimit = 1000
    static let minimumWords = 6
    static let imageLimit = 6

    let action: TradeOrderAction
    var reason = ""
    var text = ""
    var images: [NLTradeOrder.Image] = []

    init(action: TradeOrderAction, order: NLTradeOrder) {
        self.action = action
        guard action == .respond, let dispute = order.dispute else { return }
        // Each side changes its own words and pictures; sending replaces them.
        text = (order.disputeIsMine ? dispute.supplement : dispute.response) ?? ""
        images = (order.disputeIsMine ? dispute.images : dispute.responseImages) ?? []
    }

    private var words: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// Counted the way the server does.
    var count: Int { text.unicodeScalars.count }

    var textLimit: Int? {
        switch action {
        case .ship: Self.deliveryLimit
        case .dispute: Self.detailLimit
        case .respond: Self.responseLimit
        default: nil
        }
    }

    var problem: String? {
        if let textLimit, words.unicodeScalars.count > textLimit { return AppString("最多 \(textLimit) 个字") }
        if action == .cancel || action == .dispute, reason.isEmpty { return AppString("请选择原因") }
        if action == .respond || (action == .dispute && reason == TradeReason.other), words.unicodeScalars.count < Self.minimumWords {
            return AppString("请写清楚情况（至少 6 个字）")
        }
        return nil
    }

    var body: [String: Any]? {
        switch action {
        case .ship: return ["delivery_info": words]
        case .cancel: return ["reason": reason]
        case .dispute: return ["reason": words.isEmpty ? reason : "\(reason)：\(words)", "image_upload_ids": images.map(\.id)]
        case .respond: return ["response": words, "image_upload_ids": images.map(\.id)]
        case .pay, .confirm, .remind, .withdrawDispute: return nil
        }
    }
}

// MARK: - Requests

nonisolated struct NLTradeOrders: Decodable, Sendable {
    nonisolated struct Summary: Decodable, Sendable {
        nonisolated struct Todo: Decodable, Sendable, Equatable {
            let id: Int
            let status: String
            let role: String?
        }
        /// How many orders each filter of each tab holds; `all` is the lot.
        let tabs: [String: [String: Int]]?
        let todo: [Todo]?
        let todoTotal: Int?
        let pendingPayoutCents: Int?
    }
    let orders: [NLTradeOrder]
    /// What the next page asks for; 0 or missing on the last one.
    let nextBefore: Int?
    /// These two come with the first page only.
    let summary: Summary?
    let counts: [String: Int]?
    let payTypes: [String: Bool]?

    var next: Int? { nextBefore.flatMap { $0 > 0 ? $0 : nil } }
}

extension DiscourseClient {
    /// For orders: 交付信息 can be a card key, so nothing is written to the
    /// URL cache on disk.
    nonisolated private static let orderSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        return URLSession(configuration: configuration)
    }()

    nonisolated static var orders: DiscourseClient {
        var client = DiscourseClient()
        client.session = orderSession
        return client
    }

    func tradeOrders(tab: String, status: String = "", before: Int? = nil, limit: Int? = nil) async throws -> NLTradeOrders {
        var query = [URLQueryItem(name: "tab", value: tab)]
        if !status.isEmpty { query.append(URLQueryItem(name: "status", value: status)) }
        if let before { query.append(URLQueryItem(name: "before", value: "\(before)")) }
        if let limit { query.append(URLQueryItem(name: "limit", value: "\(limit)")) }
        return try await get("api/v1/trade-orders", query: query)
    }

    func tradeOrder(id: Int) async throws -> NLTradeOrder {
        let envelope: NLTradeOrderEnvelope = try await get("api/v1/trade-orders/\(id)")
        return envelope.order
    }

    /// Does one step and returns the order as it is after it, or nil for
    /// 提醒发货, which answers with nothing. Paying is `startTradePayment`. The server checks the state under a lock, so a
    /// repeat is refused rather than done twice.
    func performTradeOrder(id: Int, form: TradeOrderForm) async throws -> NLTradeOrder? {
        let path: String
        switch form.action {
        case .ship: path = "ship"
        case .confirm: path = "confirm"
        case .cancel: path = "cancel"
        case .dispute: path = "dispute"
        case .withdrawDispute: path = "dispute/withdraw"
        case .respond: path = "dispute/response"
        case .remind: path = "remind"
        case .pay: throw DiscourseError.unsupported
        }
        let data = try await send(form.action == .respond ? "PUT" : "POST", "api/v1/trade-orders/\(id)/\(path)", json: form.body)
        if form.action == .remind { return nil }
        return try NodelocJSON.decode(NLTradeOrderEnvelope.self, from: data).order
    }
}

nonisolated struct NLTradeOrderEnvelope: Decodable, Sendable {
    let order: NLTradeOrder
}
