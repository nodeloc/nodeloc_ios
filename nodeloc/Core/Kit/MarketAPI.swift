//
//  MarketAPI.swift
//  nodeloc
//
//  交易广场 (docs/specs/market.md): the trade topics of every node, with the
//  goods' facts picked out by the server, and 想要.
//

import Foundation

nonisolated struct NLMarketItem: Decodable, Sendable, Identifiable, Equatable {
    nonisolated struct Seller: Decodable, Sendable, Equatable {
        let username: String
        let name: String?
        let avatarUrl: String?
        let trustLevel: Int?
        /// 认证商家.
        let merchant: Bool?
        let deals: Int?
        let reviews: Int?
        /// 好评 in percent; nil without reviews.
        let rate: Int?
    }

    let topicId: Int
    let title: String
    /// `sell` or `buy`.
    let kind: String
    /// `on`, `hold`, `sold`.
    let status: String
    /// Has a 担保交易 on it.
    let escrow: Bool?
    let category: String?
    let priceCents: Int?
    let priceMaxCents: Int?
    /// The price in words when it isn't an amount in yuan.
    let priceText: String?
    /// `yes`, `no`, or empty when the post doesn't say.
    let bargain: String?
    let condition: String?
    let region: String?
    /// `online`, `local`, `ship`.
    let ways: [String]?
    let keywords: [String]?
    /// What the post leaves open, as a question.
    let uncertain: String?
    var wantCount: Int?
    var wanted: Bool?
    let listedAt: String?
    let imageUrl: String?
    let imageCount: Int?
    let node: String?
    let nodeName: String?
    let seller: Seller

    var id: Int { topicId }
    var isSell: Bool { kind != "buy" }
    var isSold: Bool { status == "sold" }

    /// The price as the web's card writes it.
    var priceLabel: String {
        if let low = priceCents {
            if let high = priceMaxCents, high > low {
                return "\(TradeMoney.yuan(low)) – \(TradeMoney.plain(high))"
            }
            return TradeMoney.yuan(low)
        }
        if let text = priceText, !text.isEmpty { return text }
        return isSell ? AppString("价格见帖") : AppString("预算不限")
    }

    /// An amount or the poster's own words, rather than one of our stand-ins.
    var hasPrice: Bool { priceCents != nil || priceText?.isEmpty == false }
}

nonisolated struct NLMarketPage: Decodable, Sendable {
    nonisolated struct Category: Decodable, Sendable, Equatable, Identifiable {
        let name: String
        let count: Int
        var id: String { name }
    }
    let items: [NLMarketItem]
    let total: Int
    let page: Int
    let pages: Int
    let categories: [Category]?
    /// How many there are in every category together.
    let all: Int?
    let hotKeywords: [String]?
    /// The search also matched by meaning.
    let semantic: Bool?
}

nonisolated struct NLMarketWant: Decodable, Sendable {
    let wanted: Bool
    let wantCount: Int
}

/// What 交易广场 is narrowed to; the names are the web page's own query.
nonisolated struct MarketFilter: Equatable, Hashable, Sendable {
    var kind = ""
    var category = ""
    var keyword = ""
    var price = ""
    var condition = ""
    var way = ""
    var onlyOpen = false
    var query = ""
    /// Empty leaves it to the server: 最相关 for a search, else 最新发布.
    var sort = ""
    var seller = ""

    init() {}

    /// From a `/market?…` link.
    init(queryItems: [URLQueryItem]) {
        for item in queryItems {
            let value = (item.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            switch item.name {
            case "type": kind = ["sell", "buy"].contains(value) ? value : ""
            case "cat": category = value
            case "kw": keyword = value
            case "price": price = value
            case "cond": condition = value
            case "way": way = value
            case "on": onlyOpen = value == "1"
            case "q": query = String(value.prefix(60))
            case "sort": sort = value
            case "seller": seller = value
            default: break
            }
        }
    }

    var queryItems: [URLQueryItem] {
        var items = [
            ("type", kind), ("cat", category), ("kw", keyword), ("price", price), ("cond", condition),
            ("way", way), ("q", query), ("sort", sort), ("seller", seller),
        ].filter { !$0.1.isEmpty }.map { URLQueryItem(name: $0.0, value: $0.1) }
        if onlyOpen { items.append(URLQueryItem(name: "on", value: "1")) }
        return items
    }

    /// Anything besides the order.
    var isActive: Bool {
        var plain = self
        plain.sort = ""
        return plain != MarketFilter()
    }

    /// How many of the 筛选 sheet's choices are made.
    var sheetCount: Int {
        [!price.isEmpty, !condition.isEmpty, !way.isEmpty, onlyOpen].filter { $0 }.count
    }

    var effectiveSort: String { sort.isEmpty ? (query.isEmpty ? "new" : "rel") : sort }
}

extension DiscourseClient {
    func market(_ filter: MarketFilter, page: Int) async throws -> NLMarketPage {
        try await get("api/v1/market", query: filter.queryItems + [URLQueryItem(name: "page", value: "\(page)")])
    }

    /// 想要: told when the price drops or it is reserved.
    func setMarketWanted(topicID: Int, wanted: Bool) async throws -> NLMarketWant {
        let data = try await send(wanted ? "PUT" : "DELETE", "api/v1/market/items/\(topicID)/want")
        return try NodelocJSON.decode(NLMarketWant.self, from: data)
    }
}
