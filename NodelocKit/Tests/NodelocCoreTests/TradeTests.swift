//
//  TradeTests.swift
//
//  Money typed in yuan, the fee, what a trade sends, and 交易广场's payload.
//

import Foundation
import XCTest
@testable import NodelocCore

@MainActor
final class TradeTests: XCTestCase {
    func testAmountsParseToExactCents() {
        let good: [(String, Int)] = [
            ("1", 100), ("19.99", 1999), ("19,99", 1999), ("0.29", 29), ("1.1", 110), (" 4.35 ", 435),
            ("１２．５", 1250), ("100000", 10_000_000), ("99999.99", 9_999_999),
        ]
        for (text, cents) in good { XCTAssertEqual(TradeMoney.cents(from: text), cents, text) }
        for text in ["", " ", ".", "1.", ".5", "1.234", "1,000", "1,000.50", "-1", "+1", "1e3", "abc", "1 2", "9999999999"] {
            XCTAssertNil(TradeMoney.cents(from: text), text)
        }
    }

    func testAmountsPrintWithoutFloatingPoint() {
        XCTAssertEqual(TradeMoney.yuan(1200), "¥12")
        XCTAssertEqual(TradeMoney.yuan(1205), "¥12.05")
        XCTAssertEqual(TradeMoney.yuan(29), "¥0.29")
    }

    func testFeeRoundsUpAndNeverExceedsTheGoods() {
        XCTAssertEqual(TradeMoney.fee(on: 1000, percent: 5), 50)
        XCTAssertEqual(TradeMoney.fee(on: 101, percent: 1), 2)
        XCTAssertEqual(TradeMoney.fee(on: 100, percent: 0), 0)
        XCTAssertEqual(TradeMoney.fee(on: 1, percent: 50), 1)
    }

    private func trade(_ extra: String) throws -> NLTrade {
        let json = """
        {"id": 5, "post_id": 7, "topic_id": 8, "kind": "sell", "title": "域名", "owner": "alice", "unit_price_cents": 1999,
         "quantity": 3, "sold": 1, "remaining": 2, "delivery": "手动发货", "status": "open", "fee_percent": 1,
         "dispute_fee_percent": 5, "fee_promo_ends_at": null, "allow_bargain": true, "bargain_pay_hours": 24,
         "pay_types": {"alipay": true, "usdt": false}, \(extra)}
        """
        return try NodelocJSON.decode(NLTrade.self, from: Data(json.utf8))
    }

    func testBuyerIsChargedTheFeeOnlyWhenTheSellerLeavesItToThem() throws {
        let theirs = try trade(#""seller_pays_fee": false, "offers": []"#)
        XCTAssertTrue(theirs.buyerPaysFee)
        XCTAssertEqual(theirs.buyerFee(onGoods: 1999 * 2), 40)
        let own = try trade(#""seller_pays_fee": true, "offers": []"#)
        XCTAssertEqual(own.buyerFee(onGoods: 1999 * 2), 0)
        // An older answer without the field is the seller's.
        XCTAssertFalse(try trade(#""offers": []"#).buyerPaysFee)
    }

    func testOfferCarriesItsOrderAndTradeReturnsToADraft() throws {
        let trade = try trade("""
        "seller_pays_fee": false, "offers": [{"id": 1, "user": "bob", "unit_price_cents": 1500, "quantity": 1, "note": "",
          "status": "accepted", "order_status": "closed", "updated_at": "2026-12-22T10:00:00+08:00"}]
        """)
        XCTAssertEqual(trade.offers.first?.orderStatus, "closed")
        let draft = TradeDraft(trade)
        XCTAssertEqual(draft.price, "19.99")
        XCTAssertNil(draft.validationError)
        XCTAssertEqual(draft.body["unit_price_cents"] as? Int, 1999)
        XCTAssertEqual(draft.body["seller_pays_fee"] as? Bool, false)
        XCTAssertEqual(draft.body["quantity"] as? Int, 3)
    }

    func testSaleLimits() {
        var draft = TradeDraft()
        XCTAssertNotNil(draft.validationError)
        draft.price = "0,99"
        XCTAssertNotNil(draft.validationError)
        draft.price = "100000.01"
        XCTAssertNotNil(draft.validationError)
        draft.price = "12,5"
        XCTAssertNil(draft.validationError)
        XCTAssertEqual(draft.body["unit_price_cents"] as? Int, 1250)
        XCTAssertEqual(draft.body["allow_bargain"] as? Bool, true)
        for bad in ["0", "", "10001", "x"] {
            draft.quantity = bad
            XCTAssertNotNil(draft.validationError, bad)
        }
        draft.quantity = "10000"
        draft.delivery = String(repeating: "字", count: 201)
        XCTAssertNotNil(draft.validationError)
    }

    func testWantMayLeaveTheBudgetOpen() {
        var draft = TradeDraft()
        draft.isSell = false
        XCTAssertNil(draft.validationError)
        XCTAssertEqual(draft.body["unit_price_cents"] as? Int, 0)
        XCTAssertNil(draft.body["delivery"])
        XCTAssertNil(draft.body["seller_pays_fee"])
        draft.budget = "0.5"
        XCTAssertNotNil(draft.validationError)
        draft.budget = "abc"
        XCTAssertNotNil(draft.validationError)
    }

    func testFeeComesFromTheReadersOwnTier() throws {
        func fees(_ mine: String) throws -> NLTierFees {
            try NodelocJSON.decode(NLTierFees.self, from: Data("""
            {"tiers": {"mine": \(mine), "columns": [], "rows": [{"head": "node", "label": "节点"},
              {"key": "trade-fee", "label": "成交手续费", "cells": [{"kind": "no", "n": 0}, {"kind": "percent", "n": 5}, {"kind": "percent", "n": 3}]}]},
             "roles": {"mine": null, "columns": [], "rows": []}}
            """.utf8))
        }
        XCTAssertNil(try fees("0").myTradeFeePercent)
        XCTAssertEqual(try fees("2").myTradeFeePercent, 3)
        XCTAssertNil(try fees("9").myTradeFeePercent)
    }

    func testMarketPageDecodes() throws {
        let page = try NodelocJSON.decode(NLMarketPage.self, from: Data("""
        {"items": [{"topic_id": 1, "title": "转让域名", "kind": "sell", "status": "on", "escrow": true, "category": "域名",
           "price_cents": 350000, "price_max_cents": 400050, "price_text": "", "bargain": "yes", "condition": "", "region": "",
           "ways": ["online"], "keywords": ["域名"], "uncertain": "", "want_count": 2, "wanted": false,
           "listed_at": "2026-12-23T22:47:52.676305+08:00", "image_url": null, "image_count": 0, "node": "trade", "node_name": "交易",
           "seller": {"username": "a", "name": "", "avatar_url": null, "trust_level": 0, "merchant": false, "deals": 0, "reviews": 0, "rate": null}},
          {"topic_id": 2, "title": "求购", "kind": "buy", "status": "sold", "price_cents": null, "price_text": "$60 / 3 年",
           "seller": {"username": "b", "rate": 98}}],
         "total": 2, "page": 1, "pages": 1, "page_size": 24, "categories": [{"name": "域名", "count": 13}], "all": 168,
         "hot_keywords": ["VPS"], "semantic": false, "filter": {"type": ""}}
        """.utf8))
        XCTAssertEqual(page.items[0].priceLabel, "¥3500 – 4000.50")
        XCTAssertEqual(page.items[1].priceLabel, "$60 / 3 年")
        XCTAssertEqual(page.items[1].seller.rate, 98)
        XCTAssertEqual(page.categories?.first?.count, 13)
    }

    func testMarketFilterRoundTripsThroughItsLink() throws {
        let url = try XCTUnwrap(URLComponents(string: "https://www.nodeloc.com/market?type=buy&cat=AI%20%E8%B4%A6%E5%8F%B7&on=1&seller=bob&page=3&x=1"))
        let filter = MarketFilter(queryItems: url.queryItems ?? [])
        XCTAssertEqual(filter.kind, "buy")
        XCTAssertEqual(filter.category, "AI 账号")
        XCTAssertTrue(filter.onlyOpen)
        XCTAssertTrue(filter.isActive)
        XCTAssertEqual(MarketFilter(queryItems: filter.queryItems), filter)
        XCTAssertTrue(MarketFilter().queryItems.isEmpty)
        XCTAssertFalse(MarketFilter().isActive)
        var search = MarketFilter()
        search.query = "VPS"
        XCTAssertEqual(search.effectiveSort, "rel")
        XCTAssertEqual(MarketFilter().effectiveSort, "new")
    }
}
