//
//  MarketPage.swift
//  nodeloc
//
//  交易广场 (`/market`): every node's trade topics in one place, with the web
//  page's search, filters and orders. A card opens its topic, where the
//  trading itself happens; the heart is 想要. 发布交易 opens the composer on
//  its trade form.
//

import SwiftUI

// MARK: - Store

@MainActor
@Observable
final class MarketStore {
    private let client = DiscourseClient()

    var filter: MarketFilter
    private(set) var items: [NLMarketItem] = []
    private(set) var total = 0
    private(set) var all: Int?
    private(set) var categories: [NLMarketPage.Category] = []
    private(set) var hotKeywords: [String] = []
    private(set) var semantic = false
    private(set) var isLoading = false
    private(set) var isLoadingMore = false
    private(set) var errorText: String?
    /// The next page failed: a 重试 at the end instead of loading again and again.
    private(set) var moreFailed = false
    /// What `items` answers, nil before the first answer.
    private(set) var loadedFilter: MarketFilter?
    private var page = 1
    private var pages = 1
    /// Bumped by every first-page load; older answers are dropped.
    private var generation = 0
    private var wanting: Set<Int> = []

    init(filter: MarketFilter) { self.filter = filter }

    var hasMore: Bool { page < pages }

    /// The page appearing again (back from a topic) keeps what it had.
    func loadIfNeeded() async {
        if loadedFilter != filter { await load() }
    }

    func load() async {
        generation += 1
        let mine = generation
        let asked = filter
        isLoading = true
        errorText = nil
        defer { if mine == generation { isLoading = false } }
        do {
            let result = try await client.market(asked, page: 1)
            guard mine == generation else { return }
            items = Self.unique(result.items)
            total = result.total
            all = result.all
            categories = result.categories ?? []
            hotKeywords = result.hotKeywords ?? []
            semantic = result.semantic ?? false
            page = 1
            pages = result.pages
            moreFailed = false
            loadedFilter = asked
        } catch {
            guard mine == generation, !Self.isCancellation(error) else { return }
            errorText = error.localizedDescription
        }
    }

    func loadMore() async {
        guard hasMore, !isLoading, !isLoadingMore else { return }
        let mine = generation
        isLoadingMore = true
        moreFailed = false
        defer { isLoadingMore = false }
        do {
            let result = try await client.market(loadedFilter ?? filter, page: page + 1)
            guard mine == generation else { return }
            // New posts push the list down, so a page can repeat the last one's end.
            items = Self.unique(items + result.items)
            page += 1
            pages = result.pages
        } catch {
            guard mine == generation, !Self.isCancellation(error) else { return }
            moreFailed = true
        }
    }

    func toggleWant(_ item: NLMarketItem) async {
        guard wanting.insert(item.id).inserted else { return }
        defer { wanting.remove(item.id) }
        do {
            let result = try await client.setMarketWanted(topicID: item.id, wanted: item.wanted != true)
            if let index = items.firstIndex(where: { $0.id == item.id }) {
                items[index].wanted = result.wanted
                items[index].wantCount = result.wantCount
            }
            ToastCenter.shared.show(result.wanted ? AppString("已加到想要，降价或被预订时会通知你") : AppString("已取消想要"))
        } catch {
            ToastCenter.shared.showError(error)
        }
    }

    private static func unique(_ items: [NLMarketItem]) -> [NLMarketItem] {
        var seen: Set<Int> = []
        return items.filter { seen.insert($0.id).inserted }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if case .transport(let inner)? = error as? DiscourseError {
            return inner is CancellationError || (inner as? URLError)?.code == .cancelled
        }
        return false
    }
}

/// The names of the filters' values, as on the web.
enum MarketText {
    static let prices = ["0-200", "200-1000", "1000-5000", "5000-"]
    static let conditions = ["new", "99", "95", "90", "80"]
    static let ways = ["escrow", "local", "online"]

    static func price(_ key: String) -> String {
        switch key {
        case "0-200": AppString("¥200 以内")
        case "200-1000": "¥200 – 1,000"
        case "1000-5000": "¥1,000 – 5,000"
        case "5000-": AppString("¥5,000 以上")
        default: key
        }
    }

    static func condition(_ key: String) -> String {
        switch key {
        case "new": AppString("全新")
        case "99": AppString("99 新")
        case "95": AppString("95 新")
        case "90": AppString("9 新")
        case "80": AppString("8 新及以下")
        default: key
        }
    }

    static func way(_ key: String) -> String {
        switch key {
        case "escrow": AppString("平台担保")
        case "local": AppString("同城自提")
        case "online": AppString("线上交付")
        default: key
        }
    }

    static func sort(_ key: String) -> String {
        switch key {
        case "rel": AppString("最相关")
        case "lo": AppString("价格从低到高")
        case "hi": AppString("价格从高到低")
        case "rate": AppString("卖家信誉")
        case "hot": AppString("想要的人多")
        default: AppString("最新发布")
        }
    }

    static func status(_ item: NLMarketItem) -> String {
        switch item.status {
        case "hold": AppString("已预订")
        case "sold": item.isSell ? AppString("已售出") : AppString("已结束")
        default: item.isSell ? AppString("在售") : AppString("求购中")
        }
    }
}

// MARK: - Page

struct MarketPage: View {
    @Environment(AppState.self) private var app
    let navigation: PageNavigation
    let onClose: () -> Void

    @State private var store: MarketStore
    @State private var searchText: String
    @State private var showsFilters = false
    @AppStorage("market.noticeClosed") private var noticeClosed = false

    init(filter: MarketFilter, navigation: PageNavigation, onClose: @escaping () -> Void) {
        self.navigation = navigation
        self.onClose = onClose
        _store = State(initialValue: MarketStore(filter: filter))
        _searchText = State(initialValue: filter.query)
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                SearchBox(prompt: AppString("搜商品、型号、关键词，比如 M2 16G"), text: $searchText)
                    .onSubmit { search(searchText) }
                    .onChange(of: searchText) { _, text in
                        if text.isEmpty { search("") }
                    }
                kindRow
                categoryRow
                if !store.filter.isActive, !store.hotKeywords.isEmpty { hotRow }
                activeRow
                if !noticeClosed { notice }
                summaryRow
                results
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 32)
        }
        .scrollDismissesKeyboard(.immediately)
        // Its own task: the list redrawing must not cancel the refresh.
        .refreshable { await Task { await store.load() }.value }
        .energyPageChrome(title: AppString("交易广场"), navigation: navigation, titleVisible: true, onClose: onClose)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { post() } label: {
                        Label(AppString("发布交易"), systemImage: "square.and.pencil")
                    }
                    Button {
                        if app.authed { app.pushPage(.trades) } else { requestLogin(app, .generic) }
                    } label: {
                        Label(AppString("我的交易"), systemImage: "list.bullet.rectangle")
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Theme.text)
                }
                .accessibilityLabel(AppString("发布交易"))
            }
        }
        .sheet(isPresented: $showsFilters) {
            MarketFilterSheet(filter: $store.filter)
                .standardSheet([.medium, .large])
        }
        .task(id: store.filter) { await store.loadIfNeeded() }
        .onChange(of: app.authed) { _, _ in Task { await store.load() } }
    }

    // MARK: Actions

    private func search(_ text: String) {
        let query = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        guard query != store.filter.query else { return }
        store.filter.query = query
        // 最相关 is only an order for a search.
        if query.isEmpty, store.filter.sort == "rel" { store.filter.sort = "" }
    }

    private func clearFilters() {
        let sort = store.filter.sort == "rel" ? "" : store.filter.sort
        var plain = MarketFilter()
        plain.sort = sort
        store.filter = plain
        searchText = ""
    }

    /// The composer with the trading node chosen and the trade form open.
    private func post() {
        guard app.authed else { return requestLogin(app, .generic) }
        Task {
            app.composePreselectedNode = await NodeCatalog.shared.node(slug: "trade")
            app.composeStartsTrade = true
            withAnimation(.overlayPush) { app.overlay = .compose }
        }
    }

    // MARK: Narrowing

    private var kindRow: some View {
        HStack(spacing: 10) {
            EnergySegmented(
                options: [("", AppString("全部")), ("sell", AppString("出售")), ("buy", AppString("求购"))],
                selection: store.filter.kind
            ) { store.filter.kind = $0 }
            Spacer(minLength: 0)
            Button { showsFilters = true } label: {
                HStack(spacing: 5) {
                    Image(systemName: "line.3.horizontal.decrease")
                    Text(AppString("筛选"))
                    if store.filter.sheetCount > 0 {
                        Text("\(store.filter.sheetCount)")
                            .font(Theme.body(11, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(minWidth: 18, minHeight: 18)
                            .background(Theme.accentFill, in: Capsule())
                    }
                }
                .font(Theme.body(14, weight: .bold))
                .foregroundStyle(Theme.text)
                .fixedSize()
                .frame(height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
        }
    }

    private var categoryRow: some View {
        chips {
            chip(AppString("全部"), count: store.all, isOn: store.filter.category.isEmpty) { store.filter.category = "" }
            ForEach(store.categories) { category in
                chip(category.name, count: category.count, isOn: store.filter.category == category.name) {
                    store.filter.category = store.filter.category == category.name ? "" : category.name
                }
            }
        }
    }

    private var hotRow: some View {
        chips {
            Text(AppString("大家在找"))
                .font(Theme.body(13))
                .foregroundStyle(Theme.textMuted)
            ForEach(store.hotKeywords, id: \.self) { word in
                Button { store.filter.keyword = word } label: {
                    Text(word)
                        .font(Theme.body(13, weight: .medium))
                        .foregroundStyle(Theme.accent)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.pressable)
            }
        }
    }

    /// What is narrowed besides kind and category, each taken back by a tap.
    @ViewBuilder
    private var activeRow: some View {
        let filter = store.filter
        if !filter.keyword.isEmpty || !filter.seller.isEmpty || filter.sheetCount > 0 {
            chips {
                if !filter.seller.isEmpty { removable(AppString("卖家 \(filter.seller)")) { store.filter.seller = "" } }
                if !filter.keyword.isEmpty { removable(filter.keyword) { store.filter.keyword = "" } }
                if !filter.price.isEmpty { removable(MarketText.price(filter.price)) { store.filter.price = "" } }
                if !filter.condition.isEmpty { removable(MarketText.condition(filter.condition)) { store.filter.condition = "" } }
                if !filter.way.isEmpty { removable(MarketText.way(filter.way)) { store.filter.way = "" } }
                if filter.onlyOpen { removable(AppString("只看在售")) { store.filter.onlyOpen = false } }
            }
        }
    }

    private func chips(@ViewBuilder _ content: () -> some View) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) { content() }
        }
        .scrollIndicators(.hidden)
        .scrollClipDisabled()
    }

    private func chip(_ title: String, count: Int?, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) { EnergyFilterChip(title: title, count: count, isSelected: isOn) }
            .buttonStyle(.pressable)
            .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private func removable(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title).lineLimit(1)
                Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
            }
            .font(Theme.body(13, weight: .semibold))
            .foregroundStyle(Theme.roleChipText)
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(Theme.roleChipFill, in: Capsule())
        }
        .buttonStyle(.pressable)
        .accessibilityHint(AppString("移除"))
    }

    private var notice: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "sparkles")
                .foregroundStyle(Theme.accent)
            Text(AppString("商品信息是 AI 从交易帖里整理的，虚线的是它不太确定的。一切以原帖为准。"))
                .font(Theme.body(13))
                .foregroundStyle(Theme.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            Button { withAnimation(.quick) { noticeClosed = true } } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Theme.textMuted)
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(AppString("关闭"))
        }
        .padding(12)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    @ViewBuilder
    private var summaryRow: some View {
        if store.loadedFilter != nil {
            HStack(spacing: 6) {
                Text(AppString("共 \(store.total) 条"))
                if store.semantic { Text("· " + AppString("含意思相近的")) }
                Spacer(minLength: 8)
                Menu {
                    Picker(AppString("排序"), selection: Binding(
                        get: { store.filter.effectiveSort },
                        set: { store.filter.sort = $0 }
                    )) {
                        ForEach((store.filter.query.isEmpty ? [] : ["rel"]) + ["new", "lo", "hi", "rate", "hot"], id: \.self) { key in
                            Text(MarketText.sort(key)).tag(key)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(MarketText.sort(store.filter.effectiveSort)).fontWeight(.semibold)
                        Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold))
                    }
                    .foregroundStyle(Theme.text)
                    .frame(minHeight: 32)
                }
            }
            .font(Theme.body(13))
            .foregroundStyle(Theme.textMuted)
        }
    }

    // MARK: Results

    @ViewBuilder
    private var results: some View {
        if store.items.isEmpty, let errorText = store.errorText {
            EnergyRetryView(message: errorText) { Task { await store.load() } }
        } else if store.loadedFilter == nil {
            ForEach(0..<4, id: \.self) { _ in MarketCardSkeleton() }
        } else if store.items.isEmpty {
            empty
        } else {
            // A wide screen fits two across.
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 330), spacing: 12, alignment: .top)], spacing: 12) {
                ForEach(store.items) { item in
                    MarketCard(
                        item: item,
                        isMine: item.seller.username.lowercased() == DiscourseAuth.shared.username?.lowercased(),
                        onOpen: { app.openTopicPage(id: item.topicId) },
                        onWant: {
                            guard app.authed else { return requestLogin(app, .generic) }
                            Task { await store.toggleWant(item) }
                        }
                    )
                    .onAppear {
                        if item.id == store.items.last?.id, !store.moreFailed { Task { await store.loadMore() } }
                    }
                }
            }
            .opacity(store.isLoading ? 0.5 : 1)
            .animation(.quick, value: store.isLoading)
            if store.moreFailed {
                EnergyRetryView(message: AppString("没能加载更多")) { Task { await store.loadMore() } }
            } else if store.isLoadingMore {
                ProgressView().frame(maxWidth: .infinity).padding(.vertical, 12)
            }
            if !store.hasMore {
                Text(AppString("交易都走平台担保更安全：付款后钱先由平台代收，确认收货再给卖家。"))
                    .font(Theme.body(12))
                    .foregroundStyle(Theme.textMuted)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 8)
            }
        }
    }

    private var empty: some View {
        VStack(spacing: 14) {
            EmptyStateView(
                icon: "storefront",
                message: store.filter.isActive
                    ? AppString("没有符合条件的交易\n少选几个条件试试，或者发一个求购帖让卖家来找你。")
                    : AppString("广场里还没有交易\n在交易节点里发一个出售或求购的帖子，几分钟后就会出现在这里。")
            )
            if store.filter.isActive {
                Button(action: clearFilters) { CapsuleActionLabel(title: AppString("清空筛选"), height: 44) }
                    .buttonStyle(.pressable)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }
}

// MARK: - Card

private struct MarketCard: View {
    let item: NLMarketItem
    let isMine: Bool
    let onOpen: () -> Void
    let onWant: () -> Void

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 12) {
                    picture
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.title)
                            .font(Theme.body(15, weight: .bold))
                            .foregroundStyle(Theme.text)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        priceRow
                        facts
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if hasKeywords { keywords }
                Divider().overlay(Theme.divider)
                footer
            }
            .padding(12)
            .opacity(item.isSold ? 0.6 : 1)
            .background(Theme.bg, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.divider, lineWidth: 1) }
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.pressable)
        .overlay(alignment: .bottomTrailing) { want }
    }

    private var picture: some View {
        CachedRemoteImage(url: item.imageUrl.flatMap { nodelocSiteURL($0) }, maxPointSize: 96) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            Text(glyph)
                .font(Theme.heading(30, weight: .heavy))
                .foregroundStyle(item.isSell ? Theme.roleChipText : AdminTone.amber.text)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(item.isSell ? Theme.roleChipFill : AdminTone.amber.fill)
                .accessibilityHidden(true)
        }
        .frame(width: 96, height: 96)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(alignment: .topLeading) {
            Text(MarketText.status(item))
                .font(Theme.body(11, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .frame(height: 20)
                .background(.black.opacity(0.62), in: Capsule())
                .padding(5)
        }
        .overlay(alignment: .bottomTrailing) {
            if let count = item.imageCount, count > 1 {
                Text(AppString("\(count) 张图"))
                    .font(Theme.body(10, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .frame(height: 18)
                    .background(.black.opacity(0.62), in: Capsule())
                    .padding(5)
            }
        }
    }

    private var glyph: String {
        guard item.isSell else { return AppString("求") }
        return item.category?.first.map(String.init) ?? AppString("货")
    }

    private var priceRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if !item.isSell, item.hasPrice {
                Text(AppString("预算")).font(Theme.body(12)).foregroundStyle(Theme.textMuted)
            }
            Text(item.priceLabel)
                .font(item.priceCents == nil ? Theme.body(15, weight: .bold) : Theme.heading(19, weight: .heavy))
                .foregroundStyle(item.hasPrice ? AdminTone.orange.text : Theme.textMuted)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            if item.bargain == "yes" || item.bargain == "no" {
                Text(item.bargain == "yes" ? AppString("可小刀") : AppString("不刀"))
                    .font(Theme.body(11, weight: .semibold))
                    .foregroundStyle(Theme.textMuted)
                    .fixedSize()
            }
        }
    }

    /// 担保, then the condition and where or how it changes hands.
    private var facts: some View {
        HStack(spacing: 6) {
            if item.escrow == true {
                Label(AppString("担保"), systemImage: "checkmark.shield.fill")
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(Theme.accent)
                    .fontWeight(.semibold)
                    .fixedSize()
            }
            if let detail {
                Text(detail).foregroundStyle(Theme.textMuted).lineLimit(1)
            }
        }
        .font(Theme.body(12))
    }

    private var detail: String? {
        var parts: [String] = []
        if let condition = item.condition, !condition.isEmpty { parts.append(MarketText.condition(condition)) }
        let ways = item.ways ?? []
        if let region = item.region, !region.isEmpty {
            parts.append(region)
        } else if ways.contains("online") {
            parts.append(AppString("线上交付"))
        } else if ways.contains("ship") {
            parts.append(AppString("快递"))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var hasKeywords: Bool { item.keywords?.isEmpty == false || item.uncertain?.isEmpty == false }

    /// The first few of what the AI picked out, and what the post leaves open.
    private var keywords: some View {
        FlowLayout(spacing: 6) {
            ForEach(Array((item.keywords ?? []).prefix(3).enumerated()), id: \.offset) { _, word in
                Text(word)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(Theme.chip, in: Capsule())
            }
            if let uncertain = item.uncertain, !uncertain.isEmpty {
                Text(uncertain)
                    .foregroundStyle(Theme.textMuted)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .overlay { Capsule().strokeBorder(Theme.textFaint, style: StrokeStyle(lineWidth: 1, dash: [3, 2])) }
            }
        }
        .font(Theme.body(12))
    }

    private var footer: some View {
        HStack(spacing: 8) {
            RemoteAvatar(
                url: item.seller.avatarUrl.flatMap { nodelocSiteURL($0) },
                letter: item.seller.username.first.map { String($0).uppercased() } ?? "?",
                variant: item.seller.username.unicodeScalars.reduce(0) { $0 + Int($1.value) } % 2,
                size: 28
            )
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(item.seller.name?.isEmpty == false ? item.seller.name! : item.seller.username)
                        .fontWeight(.semibold)
                        .foregroundStyle(Theme.text)
                        .lineLimit(1)
                    if item.seller.merchant == true {
                        Text(AppString("认证商家"))
                            .font(Theme.body(10, weight: .bold))
                            .foregroundStyle(Theme.tierChipText)
                            .padding(.horizontal, 5)
                            .frame(height: 16)
                            .background(Theme.tierChipFill, in: Capsule())
                            .fixedSize()
                    }
                    Text(record).foregroundStyle(Theme.textMuted).lineLimit(1)
                }
                Text(origin).font(Theme.body(11)).foregroundStyle(Theme.textMuted).lineLimit(1)
            }
            .font(Theme.body(12))
            Spacer(minLength: 0)
            // The heart is laid over this corner, outside the card's own button.
            wantLabel.hidden()
        }
    }

    private var record: String {
        let deals = item.seller.deals ?? 0
        var parts: [String] = []
        if let rate = item.seller.rate { parts.append(AppString("好评 \(rate)%")) }
        parts.append(deals > 0 ? AppString("成交 \(deals) 笔") : AppString("暂无成交"))
        return parts.joined(separator: " · ")
    }

    private var origin: String {
        [item.node.map { "n/\($0)" }, item.listedAt.map { DiscourseFormat.relative($0) }].compactMap(\.self).joined(separator: " · ")
    }

    @ViewBuilder
    private var want: some View {
        if isMine {
            wantLabel.padding(12)
        } else {
            Button(action: onWant) { wantLabel.padding(12).contentShape(Rectangle()) }
                .buttonStyle(.pressable)
                .accessibilityLabel(item.wanted == true ? AppString("取消想要") : AppString("想要"))
                .accessibilityValue("\(item.wantCount ?? 0)")
        }
    }

    private var wantLabel: some View {
        HStack(spacing: 4) {
            Image(systemName: item.wanted == true ? "heart.fill" : "heart")
                .foregroundStyle(item.wanted == true ? Theme.love : Theme.textMuted)
            Text("\(item.wantCount ?? 0)")
                .monospacedDigit()
                .foregroundStyle(Theme.textMuted)
        }
        .font(Theme.body(13, weight: .semibold))
        .frame(minHeight: 28)
    }
}

private struct MarketCardSkeleton: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(Theme.surface)
            .frame(height: 168)
            .accessibilityHidden(true)
    }
}

// MARK: - Filters

private struct MarketFilterSheet: View {
    @Binding var filter: MarketFilter
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Toggle(AppString("只看在售"), isOn: $filter.onlyOpen)
                picker(AppString("价格"), $filter.price, MarketText.prices, { MarketText.price($0) })
                picker(AppString("成色"), $filter.condition, MarketText.conditions, { MarketText.condition($0) })
                picker(AppString("交付"), $filter.way, MarketText.ways, { MarketText.way($0) })
            }
            .navigationTitle(AppString("筛选"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppString("清空筛选")) {
                        filter.onlyOpen = false
                        filter.price = ""
                        filter.condition = ""
                        filter.way = ""
                    }
                    .disabled(filter.sheetCount == 0)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppString("完成")) { dismiss() }
                }
            }
        }
    }

    private func picker(_ title: String, _ selection: Binding<String>, _ keys: [String], _ name: @escaping (String) -> String) -> some View {
        Picker(title, selection: selection) {
            Text(AppString("不限")).tag("")
            ForEach(keys, id: \.self) { Text(name($0)).tag($0) }
        }
    }
}
