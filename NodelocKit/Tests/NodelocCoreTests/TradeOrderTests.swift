//
//  TradeOrderTests.swift
//
//  Orders in every state, as each side reads them, and what an action sends.
//

import Foundation
import XCTest
@testable import NodelocCore

@MainActor
final class TradeOrderTests: XCTestCase {
    /// The server's order, ¥100 × 1, with whatever a state changes.
    private func order(_ changes: [String: Any] = [:]) throws -> NLTradeOrder {
        var json: [String: Any] = [
            "id": 7, "trade_id": 3, "topic_id": 9, "title": "域名", "trade_kind": "sell", "bargain": false,
            "role": "buyer", "buyer": "bob", "seller": "alice", "buyer_avatar": NSNull(), "seller_avatar": "/a.png",
            "quantity": 1, "unit_price_cents": 10000, "amount_cents": 10000, "buyer_pays_fee": false,
            "buyer_fee_cents": 0, "total_cents": 10000, "fee_percent": 5, "dispute_fee_percent": 10,
            "status": "pending_payment", "pay_by": "2026-12-24T10:15:00Z", "delivery_info": "",
            "ship_by": NSNull(), "confirm_by": NSNull(), "created_at": "2026-12-24T10:00:00Z", "paid_at": NSNull(),
            "shipped_at": NSNull(), "completed_at": NSNull(), "cancelled_at": NSNull(), "closed_by": "",
            "cancel_reason": "", "fee_cents": 0, "payout_cents": 0, "refund_cents": 0, "refunds": [Any](),
            "dispute": NSNull(), "actions": [String](), "todo": false,
        ]
        json.merge(changes) { $1 }
        return try NodelocJSON.decode(NLTradeOrderEnvelope.self, from: JSONSerialization.data(withJSONObject: ["order": json])).order
    }

    private func value(_ order: NLTradeOrder, _ label: String) -> String? { order.facts.first { $0.label == label }?.value }

    func testWaitingForPayment() throws {
        let buyer = try order(["actions": ["pay", "cancel"], "payment_number": "P1", "todo": true])
        XCTAssertEqual(buyer.availableActions, [.pay, .cancel])
        XCTAssertEqual(buyer.paymentNumber, "P1")
        XCTAssertEqual(value(buyer, "你需支付"), "¥100")
        XCTAssertEqual(buyer.notice?.tone, .amber)
        XCTAssertNotNil(buyer.notice?.until)
        XCTAssertEqual(buyer.steps.map(\.state), [.done, .current, .waiting, .waiting, .waiting])
        let seller = try order(["role": "seller"])
        XCTAssertEqual(seller.availableActions, [])
        XCTAssertNil(seller.notice?.until)
        XCTAssertEqual(value(seller, "预计到账"), "¥95")
        XCTAssertNil(seller.paymentNumber)
    }

    func testTheBuyerBearingTheFee() throws {
        let fee: [String: Any] = ["buyer_pays_fee": true, "buyer_fee_cents": 500, "total_cents": 10500]
        let buyer = try order(fee)
        XCTAssertEqual(buyer.paidCents, 10500)
        XCTAssertEqual(value(buyer, "你需支付"), "¥105")
        XCTAssertEqual(value(buyer, "手续费 5%"), "+¥5")
        let seller = try order(fee.merging(["role": "seller"]) { $1 })
        XCTAssertEqual(value(seller, "手续费 5%"), "买家另付")
        XCTAssertEqual(value(seller, "预计到账"), "¥100")
    }

    func testPaidAndShipped() throws {
        let paid: [String: Any] = ["status": "paid", "paid_at": "2026-12-24T10:05:00Z", "ship_by": "2026-12-27T10:05:00Z"]
        XCTAssertEqual(try order(paid.merging(["actions": ["remind", "cancel", "dispute"]]) { $1 }).availableActions, [.remind, .cancel, .dispute])
        let seller = try order(paid.merging(["role": "seller", "actions": ["cancel", "dispute", "ship"]]) { $1 })
        XCTAssertEqual(seller.availableActions, [.ship, .cancel, .dispute])
        XCTAssertNotNil(seller.notice?.until)

        let shipped = try order([
            "status": "shipped", "paid_at": "2026-12-24T10:05:00Z", "shipped_at": "2026-12-24T11:00:00Z",
            "confirm_by": "2026-12-31T11:00:00Z", "delivery_info": "KEY-1", "actions": ["confirm", "dispute"],
        ])
        XCTAssertEqual(shipped.availableActions, [.confirm, .dispute])
        XCTAssertEqual(shipped.deliveryInfo, "KEY-1")
        XCTAssertEqual(shipped.steps.filter { $0.state == .done }.count, 3)
        XCTAssertEqual(shipped.timeline.map(\.title), ["卖家发货", "你付款，钱由平台代收", "你下单"])
    }

    func testCompleted() throws {
        let done = try order([
            "role": "seller", "status": "completed", "completed_at": "2026-12-25T10:00:00Z", "closed_by": "buyer",
            "fee_cents": 500, "payout_cents": 9500,
        ])
        XCTAssertEqual(value(done, "已到账"), "¥95")
        XCTAssertEqual(value(done, "手续费 5%"), "−¥5")
        XCTAssertNil(done.notice)
        XCTAssertEqual(done.timeline.first?.title, "买家确认收货，扣除手续费 ¥5 后 ¥95 记入余额")
        XCTAssertTrue(done.steps.allSatisfy { $0.state == .done })
    }

    func testCalledOff() throws {
        let cancelled = try order([
            "status": "cancelled", "closed_by": "seller", "cancel_reason": "库存没了", "cancelled_at": "2026-12-24T12:00:00Z",
            "refund_cents": 10000, "refunds": [["amount_cents": 10000, "status": "pending", "done_at": NSNull(), "created_at": "2026-12-24T12:00:00Z"]],
        ])
        XCTAssertEqual(cancelled.notice?.text, "卖家取消了订单，已全额退款：库存没了")
        XCTAssertEqual(value(cancelled, "退款"), "¥100")
        XCTAssertEqual(cancelled.refunds?.first?.status, "pending")
        XCTAssertEqual(cancelled.steps, [])
        let closed = try order(["status": "closed", "closed_by": "timeout"])
        XCTAssertEqual(NLTradeOrder.statusTitle(closed.status), "已关闭")
        XCTAssertEqual(closed.notice?.text, "付款期限已过，订单已关闭")
        XCTAssertEqual(value(closed, "付款"), "没有付款")
    }

    private func dispute(_ changes: [String: Any] = [:]) -> [String: Any] {
        [
            "opened_by": "buyer", "from_status": "shipped", "reason": "没收到货", "response": "", "responded_at": NSNull(),
            "supplement": "补一句话说明", "supplemented_at": "2026-12-26T10:00:00Z", "images": [["id": 1, "url": "/x.png"]],
            "response_images": [["id": 2, "url": "/y.png"]], "created_at": "2026-12-25T10:00:00Z", "outcome": "", "note": "", "resolved_at": NSNull(),
        ].merging(changes) { $1 }
    }

    func testDisputed() throws {
        let frozen: [String: Any] = ["status": "disputed", "shipped_at": "2026-12-24T11:00:00Z", "dispute": dispute()]
        let mine = try order(frozen.merging(["actions": ["respond", "withdraw_dispute"]]) { $1 })
        XCTAssertEqual(mine.availableActions, [.respond, .withdrawDispute])
        XCTAssertTrue(mine.disputeIsMine)
        XCTAssertEqual(mine.steps[3].state, .disputed)
        // Each side edits its own words and pictures.
        let form = TradeOrderForm(action: .respond, order: mine)
        XCTAssertEqual(form.text, "补一句话说明")
        XCTAssertEqual(form.images.map(\.id), [1])

        let seller = try order(frozen.merging(["role": "seller", "actions": ["respond"]]) { $1 })
        XCTAssertFalse(seller.disputeIsMine)
        XCTAssertEqual(TradeOrderForm(action: .respond, order: seller).images.map(\.id), [2])
        XCTAssertEqual(value(seller, "预计到账"), "等平台处理")
        // Settling belongs to the web's admin pages.
        XCTAssertEqual(try order(frozen.merging(["role": "staff", "actions": ["resolve", "withdraw_dispute"]]) { $1 }).availableActions, [])
    }

    func testSettled() throws {
        let settled = try order([
            "status": "resolved", "refund_cents": 4000, "payout_cents": 5000, "fee_cents": 1000,
            "dispute": dispute(["outcome": "split", "resolved_at": "2026-12-27T10:00:00Z"]),
        ])
        XCTAssertEqual(value(settled, "退给买家"), "¥40")
        XCTAssertEqual(value(settled, "给卖家"), "¥50")
        XCTAssertEqual(value(settled, "纠纷手续费 10%"), "¥10")
        XCTAssertEqual(settled.timeline.first?.title, "平台处理：按比例分")
    }

    func testAnUnknownStateOrActionIsShownNotOffered() throws {
        let odd = try order(["status": "frozen", "actions": ["teleport", "cancel"]])
        XCTAssertEqual(odd.availableActions, [.cancel])
        XCTAssertEqual(NLTradeOrder.statusTitle(odd.status), "frozen")
        XCTAssertNil(odd.notice)
    }

    func testFormsCheckWhatTheServerWould() throws {
        let some = try order()
        var ship = TradeOrderForm(action: .ship, order: some)
        XCTAssertNil(ship.problem)
        ship.text = String(repeating: "字", count: 2001)
        XCTAssertNotNil(ship.problem)
        ship.text = "  KEY-1\n"
        XCTAssertEqual(ship.body?["delivery_info"] as? String, "KEY-1")

        var cancel = TradeOrderForm(action: .cancel, order: some)
        XCTAssertNotNil(cancel.problem)
        cancel.reason = "其他"
        XCTAssertNil(cancel.problem)

        var ask = TradeOrderForm(action: .dispute, order: some)
        ask.reason = "没收到货"
        XCTAssertNil(ask.problem)
        XCTAssertEqual(ask.body?["reason"] as? String, "没收到货")
        ask.reason = TradeReason.other
        XCTAssertNotNil(ask.problem)
        ask.text = "对方一直没有回复"
        ask.images = [.init(id: 4, url: "/z.png")]
        XCTAssertNil(ask.problem)
        XCTAssertEqual(ask.body?["reason"] as? String, "其他：对方一直没有回复")
        XCTAssertEqual(ask.body?["image_upload_ids"] as? [Int], [4])
        XCTAssertNil(TradeOrderForm(action: .confirm, order: some).body)
    }

    func testTheListsNumbersAndItsEnd() throws {
        let json = """
        {"orders": [], "next_before": 0, "pay_types": {"alipay": true, "usdt": false},
         "summary": {"tabs": {"bought": {"all": 3, "pending_payment": 1}}, "todo": [{"id": 7, "status": "pending_payment", "role": "buyer"}],
                     "todo_total": 1, "pending_payout_cents": 9500}, "counts": {"bought": 1, "sold": 0, "disputes": 0}}
        """
        let page = try NodelocJSON.decode(NLTradeOrders.self, from: Data(json.utf8))
        XCTAssertNil(page.next)
        XCTAssertEqual(page.summary?.tabs?["bought"]?["pending_payment"], 1)
        XCTAssertEqual(page.summary?.todo?.first?.id, 7)
        XCTAssertEqual(page.payTypes?["alipay"], true)
    }

    func testTimeLeft() {
        let now = Date(timeIntervalSince1970: 0)
        let cases: [(Double, String)] = [
            (-1, "已过期限"), (61, "还剩 2 分钟"), (3600, "还剩 1 小时"), (5400, "还剩 1 小时 30 分钟"), (90000, "还剩 1 天 1 小时"),
        ]
        for (seconds, text) in cases {
            XCTAssertEqual(NLTradeOrder.remaining(until: now.addingTimeInterval(seconds), now: now), text)
        }
    }
}
