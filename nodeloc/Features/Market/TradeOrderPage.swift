//
//  TradeOrderPage.swift
//  nodeloc
//
//  One 担保交易 order: where it stands and until when, the money, what was
//  delivered, a dispute's two sides, the timeline, and the steps the server
//  lets this reader take. Opened from 我的交易, order notifications and
//  `/trades?order=N` links.
//

import SwiftUI

@MainActor
@Observable
final class TradeOrderStore {
    let id: Int
    private(set) var order: NLTradeOrder?
    private(set) var payTypes: [String: Bool] = [:]
    private(set) var errorText: String?
    private(set) var isLoading = false
    private(set) var isWorking = false
    /// Back from the payment page and asking whether the money arrived.
    private(set) var isCheckingPayment = false
    /// The payment page was opened; what came of it isn't known yet.
    private(set) var openedPayment = false

    private let client = DiscourseClient.orders
    /// Bumped by every answer taken, so a slower, older one is dropped.
    private var generation = 0

    init(id: Int) { self.id = id }

    /// A store that only shows an order (previews).
    init(order: NLTradeOrder, payTypes: [String: Bool] = [:]) {
        id = order.id
        self.order = order
        self.payTypes = payTypes
    }

    func load() async {
        let mine = generation
        isLoading = true
        defer { isLoading = false }
        do {
            let fresh = try await client.tradeOrder(id: id)
            if mine == generation { take(fresh) }
        } catch is CancellationError {
        } catch {
            if (error as? URLError)?.code != .cancelled, mine == generation { errorText = error.localizedDescription }
        }
        // Which channels work comes with the list, not with the order.
        if order?.availableActions.contains(.pay) == true, payTypes.isEmpty,
           let page = try? await client.tradeOrders(tab: "bought", limit: 1) {
            payTypes = page.payTypes ?? [:]
        }
    }

    private func take(_ fresh: NLTradeOrder) {
        generation += 1
        order = fresh
        errorText = nil
        if fresh.status != "pending_payment" { openedPayment = false }
    }

    /// Does the form's step. Returns why it didn't happen, or nil.
    func perform(_ form: TradeOrderForm) async -> String? {
        guard !isWorking else { return AppString("正在提交") }
        isWorking = true
        defer { isWorking = false }
        do {
            if let fresh = try await client.performTradeOrder(id: id, form: form) {
                take(fresh)
            } else {
                await load()
            }
            return nil
        } catch {
            let message = error.localizedDescription
            // The order may have moved on, or the step may have gone through
            // with only its answer lost: what the server says now decides.
            await load()
            return message
        }
    }

    enum Payment { case page(URL), details(String), failed(String) }

    func startPayment(_ payType: String) async -> Payment? {
        guard !isWorking, let number = order?.paymentNumber, !number.isEmpty else { return nil }
        isWorking = true
        defer { isWorking = false }
        do {
            let start = try await client.startTradePayment(paymentNumber: number, payType: payType)
            guard let info = start.payInfo, !info.isEmpty else { return .failed(AppString("没能打开付款页，请稍后再试")) }
            openedPayment = true
            if start.payType == "jump" {
                guard let url = URL(string: info) else { return .failed(AppString("没能打开付款页，请稍后再试")) }
                return .page(url)
            }
            return .details(info)
        } catch {
            let message = error.localizedDescription
            await load()
            return .failed(message)
        }
    }

    /// The gateway tells the server, not the app, so the order is read a few
    /// times. Only its own status says it was paid.
    func checkPayment() async {
        guard openedPayment, !isCheckingPayment else { return }
        isCheckingPayment = true
        defer { isCheckingPayment = false }
        for attempt in 0..<8 {
            if attempt > 0 { try? await Task.sleep(for: .seconds(3)) }
            if Task.isCancelled { return }
            await load()
            guard order?.status == "pending_payment" else {
                if order?.status == "paid" { ToastCenter.shared.show(AppString("已收到付款，等卖家发货")) }
                return
            }
        }
    }
}

struct TradeOrderPage: View {
    @Environment(AppState.self) private var app
    @Environment(BrowserState.self) private var browser
    @Environment(\.scenePhase) private var scenePhase
    let navigation: PageNavigation
    let onClose: () -> Void

    @State private var store: TradeOrderStore
    @State private var acting: TradeOrderAction?
    @State private var choosingPayment = false
    @State private var payDetails: String?
    @State private var viewing: [PostImage] = []
    @State private var viewingIndex = 0
    @State private var paymentCheck: Task<Void, Never>?

    init(id: Int, navigation: PageNavigation, onClose: @escaping () -> Void) {
        self.init(store: TradeOrderStore(id: id), navigation: navigation, onClose: onClose)
    }

    init(store: TradeOrderStore, navigation: PageNavigation, onClose: @escaping () -> Void) {
        self.navigation = navigation
        self.onClose = onClose
        _store = State(initialValue: store)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let order = store.order {
                    content(order)
                } else if !app.authed {
                    signedOut
                } else if let error = store.errorText {
                    EnergyRetryView(message: error) { Task { await store.load() } }
                        .padding(.top, 60)
                } else {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 80)
                }
            }
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .background(Theme.bg)
        .refreshable { await Task { await store.load() }.value }
        .energyPageChrome(title: AppString("订单 #\(String(store.id))"), navigation: navigation, titleVisible: true, onClose: onClose)
        .safeAreaInset(edge: .bottom) {
            if let order = store.order, let main = order.availableActions.first(where: \.isPrimary) { mainButton(main, order) }
        }
        .task(id: app.authed) { if app.authed { await store.load() } }
        // Back from the payment page, or from 支付宝 itself.
        .onChange(of: browser.url) { old, new in if old != nil, new == nil { checkPayment() } }
        .onChange(of: scenePhase) { old, new in
            guard new == .active, old != .active, browser.url == nil, app.authed else { return }
            if store.openedPayment { checkPayment() } else { Task { await store.load() } }
        }
        .onDisappear { if browser.url == nil { paymentCheck?.cancel() } }
        .sheet(item: $acting) { action in
            if let order = store.order {
                TradeOrderActionSheet(order: order, action: action) { form in await submit(form, on: order) }
            }
        }
        .alert(AppString("付款 \(TradeMoney.yuan(store.order?.paidCents ?? 0))"), isPresented: $choosingPayment) {
            ForEach(payChannels, id: \.0) { key, title in
                Button(AppString("用\(title)付")) { pay(key) }
            }
            Button(AppString("取消"), role: .cancel) {}
        } message: {
            Text(AppString("平台代收款，你确认收货后才打给卖家。"))
        }
        .alert(AppString("用下面的信息付款"), isPresented: Binding(get: { payDetails != nil }, set: { if !$0 { payDetails = nil } })) {
            Button(AppString("复制")) { UIPasteboard.general.string = payDetails; checkPayment() }
            Button(AppString("知道了"), role: .cancel) { checkPayment() }
        } message: {
            Text(payDetails ?? "")
        }
        .postImageFullScreen(images: $viewing, selection: $viewingIndex, presentation: nil)
    }

    private var signedOut: some View {
        VStack(spacing: 14) {
            EmptyStateView(icon: "person.crop.circle", message: AppString("登录后才能查看订单"))
            Button { requestLogin(app, .generic) } label: { CapsuleActionLabel(title: AppString("登录"), style: .filled) }
                .buttonStyle(.pressable)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }

    // MARK: Content

    @ViewBuilder
    private func content(_ order: NLTradeOrder) -> some View {
        if let error = store.errorText {
            note(AppString("没能刷新，下面可能不是最新的：\(error)"), tone: .amber)
        }
        head(order)
        if order.status == "pending_payment", store.openedPayment || store.isCheckingPayment {
            HStack(spacing: 10) {
                if store.isCheckingPayment { ProgressView() }
                Text(store.isCheckingPayment ? AppString("正在确认付款结果…") : AppString("还没收到付款。如果已经付了，到账可能要等一会儿，下拉可以刷新，不要重复付款。"))
                    .font(Theme.body(14))
                    .foregroundStyle(AdminTone.amber.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AdminTone.amber.fill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        let others = order.availableActions.filter { !$0.isPrimary }
        if !others.isEmpty {
            FlowLayout(spacing: 8) {
                ForEach(others) { action in
                    Button { begin(action, order) } label: {
                        Text(Self.title(action, order))
                            .font(Theme.body(14, weight: .bold))
                            .foregroundStyle(action == .dispute || action == .cancel ? Theme.danger : Theme.text)
                            .padding(.horizontal, 16)
                            .frame(minHeight: 40)
                            .background(Theme.chip, in: Capsule())
                    }
                    .buttonStyle(.pressable)
                    .disabled(store.isWorking)
                }
            }
        }
        people(order)
        money(order)
        if let info = order.deliveryInfo, !info.isEmpty { delivery(info) }
        if let dispute = order.dispute { disputeCard(dispute, order) }
        history(order)
        if order.role == "staff" {
            Text(AppString("处理纠纷请到网页的管理后台。"))
                .font(Theme.body(13))
                .foregroundStyle(Theme.textMuted)
        }
    }

    private func head(_ order: NLTradeOrder) -> some View {
        TradeOrderCardBox {
            FlowLayout(spacing: 6) {
                TradeOrderPill(text: NLTradeOrder.statusTitle(order.status), tone: order.statusTone)
                if order.bargain == true { TradeOrderPill(text: AppString("砍价成交"), tone: .neutral) }
                if order.todo == true { TradeOrderPill(text: AppString("待你处理"), tone: .green) }
            }
            Button {
                if let topic = order.topicId { app.openTopicPage(id: topic) }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(order.title)
                        .font(Theme.body(18, weight: .bold))
                        .foregroundStyle(Theme.text)
                        .multilineTextAlignment(.leading)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Theme.textFaint)
                }
            }
            .buttonStyle(.pressable)
            .disabled(order.topicId == nil)
            if !order.steps.isEmpty { TradeOrderSteps(steps: order.steps) }
            if let notice = order.notice {
                VStack(alignment: .leading, spacing: 4) {
                    Text(notice.text).fixedSize(horizontal: false, vertical: true)
                    if let until = notice.until {
                        TimelineView(.periodic(from: .now, by: 30)) { context in
                            Text(NLTradeOrder.remaining(until: until, now: context.date)).fontWeight(.bold)
                        }
                    }
                }
                .font(Theme.body(14))
                .foregroundStyle(notice.tone.text)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(notice.tone.fill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
    }

    @ViewBuilder
    private func people(_ order: NLTradeOrder) -> some View {
        if order.role == "staff" {
            TradeOrderCardBox {
                person(order.buyer, avatar: order.buyerAvatar, label: AppString("买家"))
                person(order.seller, avatar: order.sellerAvatar, label: AppString("卖家"))
            }
        } else if let name = order.otherName {
            TradeOrderCardBox {
                HStack(spacing: 10) {
                    person(name, avatar: order.otherAvatar, label: order.isSeller ? AppString("买家") : AppString("卖家"))
                    Button {
                        app.pageStack.removeAll()
                        app.openDirectMessage(username: name)
                    } label: {
                        CapsuleActionLabel(title: AppString("私信"))
                    }
                    .buttonStyle(.pressable)
                }
            }
        }
    }

    @ViewBuilder
    private func person(_ name: String?, avatar: String?, label: String) -> some View {
        if let name {
            Button { app.openProfile(username: name) } label: {
                HStack(spacing: 10) {
                    RemoteAvatar(
                        url: avatar.flatMap { nodelocSiteURL($0) },
                        letter: name.first.map { String($0).uppercased() } ?? "?",
                        variant: name.unicodeScalars.reduce(0) { $0 + Int($1.value) } % 2,
                        size: 36
                    )
                    VStack(alignment: .leading, spacing: 1) {
                        Text(label).font(Theme.body(12)).foregroundStyle(Theme.textMuted)
                        Text("u/\(name)").font(Theme.body(15, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
        }
    }

    private func money(_ order: NLTradeOrder) -> some View {
        TradeOrderCardBox {
            ForEach(Array(order.facts.enumerated()), id: \.offset) { index, fact in
                row(fact.label, fact.value, strong: index == order.facts.count - 1 && !["resolved", "cancelled", "closed"].contains(order.status))
            }
            // The seller hears how much went back, the buyer how far it is.
            if !order.isSeller {
                ForEach(Array((order.refunds ?? []).enumerated()), id: \.offset) { _, refund in
                    row(AppString("退款进度"), "\(TradeMoney.yuan(refund.amountCents)) · \(NLTradeOrder.refundTitle(refund.status))")
                }
            }
            if let number = order.paymentNumber, !number.isEmpty {
                HStack {
                    row(AppString("付款单号"), number)
                    TradeOrderCopyButton(text: number)
                }
            }
        }
    }

    private func row(_ label: String, _ value: String, strong: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).font(Theme.body(14)).foregroundStyle(Theme.textMuted)
            Spacer(minLength: 0)
            Text(value)
                .font(Theme.body(strong ? 16 : 14, weight: strong ? .bold : .semibold))
                .foregroundStyle(Theme.text)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }

    private func delivery(_ info: String) -> some View {
        TradeOrderCardBox {
            HStack {
                Text(AppString("交付信息")).font(Theme.body(15, weight: .bold)).foregroundStyle(Theme.text)
                Spacer()
                TradeOrderCopyButton(text: info)
            }
            Text(info)
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(Theme.text)
                .textSelection(.enabled)
                .privacySensitive()
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            Text(AppString("只有买卖双方和处理纠纷的管理员能看到。"))
                .font(Theme.body(12))
                .foregroundStyle(Theme.textMuted)
        }
    }

    private func disputeCard(_ dispute: NLTradeOrder.Dispute, _ order: NLTradeOrder) -> some View {
        let byBuyer = dispute.openedBy == "buyer"
        let settled = dispute.resolvedAt != nil
        return TradeOrderCardBox {
            Text(AppString("纠纷")).font(Theme.body(15, weight: .bold)).foregroundStyle(Theme.text)
            side(byBuyer ? AppString("买家的理由") : AppString("卖家的理由"), text: dispute.reason, extra: dispute.supplement, images: dispute.images)
            side(
                byBuyer ? AppString("卖家的说明") : AppString("买家的说明"),
                text: dispute.response?.isEmpty == false ? dispute.response : (settled ? AppString("没有补充说明") : AppString("还没有补充说明")),
                extra: nil, images: dispute.responseImages
            )
            side(
                AppString("平台的处理"),
                text: settled ? NLTradeOrder.outcomeTitle(dispute.outcome ?? "") : AppString("处理中"),
                extra: nil, images: nil
            )
            if settled, let note = dispute.note, !note.isEmpty {
                Text(note).font(Theme.body(14)).foregroundStyle(Theme.text)
            }
        }
    }

    @ViewBuilder
    private func side(_ title: String, text: String?, extra: String?, images: [NLTradeOrder.Image]?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(Theme.body(12)).foregroundStyle(Theme.textMuted)
            Text(text ?? "").font(Theme.body(14)).foregroundStyle(Theme.text).textSelection(.enabled)
            if let extra, !extra.isEmpty {
                Text(AppString("补充：\(extra)")).font(Theme.body(14)).foregroundStyle(Theme.text).textSelection(.enabled)
            }
            if let images, !images.isEmpty {
                FlowLayout(spacing: 8) {
                    ForEach(Array(images.enumerated()), id: \.element.id) { index, image in
                        Button {
                            viewingIndex = index
                            viewing = images.map { PostImage(src: nodelocSiteURL($0.url)?.absoluteString ?? $0.url) }
                        } label: {
                            TradeEvidenceThumb(url: image.url)
                        }
                        .buttonStyle(.pressable)
                        .accessibilityLabel(AppString("截图 \(index + 1)"))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func history(_ order: NLTradeOrder) -> some View {
        TradeOrderCardBox {
            Text(AppString("时间线")).font(Theme.body(15, weight: .bold)).foregroundStyle(Theme.text)
            ForEach(Array(order.timeline.enumerated()), id: \.offset) { index, event in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Circle().fill(index == 0 ? Theme.accent : Theme.textFaint).frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(event.title)
                            .font(Theme.body(14, weight: index == 0 ? .bold : .medium))
                            .foregroundStyle(Theme.text)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(NLTradeOrder.moment(event.at)).font(Theme.body(12)).foregroundStyle(Theme.textMuted)
                    }
                }
            }
        }
    }

    private func note(_ text: String, tone: AdminTone) -> some View {
        Text(text)
            .font(Theme.body(13))
            .foregroundStyle(tone.text)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(tone.fill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: Actions

    static func title(_ action: TradeOrderAction, _ order: NLTradeOrder) -> String {
        switch action {
        case .pay: AppString("去付款 · \(TradeMoney.yuan(order.paidCents))")
        case .ship: AppString("填写交付信息并发货")
        case .confirm: AppString("确认收货")
        case .respond: AppString("补充说明或证据")
        case .remind: AppString("提醒卖家发货")
        case .cancel: order.isSeller ? AppString("无法发货，取消订单") : AppString("取消订单")
        case .dispute: AppString("申请平台介入")
        case .withdrawDispute: AppString("撤销申请")
        }
    }

    private func mainButton(_ action: TradeOrderAction, _ order: NLTradeOrder) -> some View {
        let unavailable = action == .pay && payChannels.isEmpty
        return VStack(spacing: 6) {
            Button { begin(action, order) } label: {
                Group {
                    if store.isWorking { ProgressView().tint(.white) } else { Text(Self.title(action, order)) }
                }
                .font(Theme.body(16, weight: .bold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 50)
                .background(unavailable ? Theme.textFaint : Theme.accentFill, in: Capsule())
            }
            .buttonStyle(.pressable)
            .disabled(store.isWorking || unavailable)
            if unavailable, !store.isLoading {
                Text(AppString("站点的付款渠道暂时不可用")).font(Theme.body(12)).foregroundStyle(Theme.textMuted)
            }
        }
        .frame(maxWidth: 720)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(Theme.bg)
    }

    private var payChannels: [(String, String)] {
        [("alipay", AppString("支付宝")), ("usdt", "USDT · TRC20")].filter { store.payTypes[$0.0] == true }
    }

    private func begin(_ action: TradeOrderAction, _ order: NLTradeOrder) {
        switch action {
        case .pay: choosingPayment = true
        case .remind:
            Task {
                if let problem = await store.perform(TradeOrderForm(action: .remind, order: order)) {
                    ToastCenter.shared.show(problem)
                } else {
                    ToastCenter.shared.show(AppString("已提醒卖家发货"))
                }
            }
        default: acting = action
        }
    }

    /// Returns why the sheet should stay open, or nil once it is done with.
    private func submit(_ form: TradeOrderForm, on order: NLTradeOrder) async -> String? {
        guard let problem = await store.perform(form) else {
            ToastCenter.shared.show(Self.done(form.action, order))
            return nil
        }
        // Refused because the order has moved on: the form has nothing left
        // to do, and the page underneath shows where it is.
        if let now = store.order, !now.availableActions.contains(form.action) {
            ToastCenter.shared.show(AppString("订单状态已更新，请看最新情况"))
            return nil
        }
        return problem
    }

    private static func done(_ action: TradeOrderAction, _ order: NLTradeOrder) -> String {
        switch action {
        case .confirm: AppString("已确认收货，交易完成")
        case .ship: AppString("已发货，买家确认收货后结算到余额")
        case .dispute: AppString("已申请平台介入")
        case .respond: AppString("补充说明已提交")
        case .withdrawDispute: AppString("已撤销平台介入申请，订单恢复了")
        case .cancel:
            order.status == "pending_payment" ? AppString("订单已取消")
                : order.isSeller ? AppString("订单已取消，货款会原路退回给买家") : AppString("订单已取消，钱会全额退回")
        case .pay, .remind: ""
        }
    }

    private func pay(_ payType: String) {
        Task {
            switch await store.startPayment(payType) {
            case .page(let url): browser.open(url)
            case .details(let text): payDetails = text
            case .failed(let problem): ToastCenter.shared.show(problem)
            case nil: break
            }
        }
    }

    private func checkPayment() {
        guard store.openedPayment, !store.isCheckingPayment else { return }
        paymentCheck = Task { await store.checkPayment() }
    }
}

// MARK: - Pieces

struct TradeOrderCardBox<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.bg, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.divider, lineWidth: 1))
    }
}

struct TradeOrderPill: View {
    let text: String
    let tone: NLTradeOrder.Tone

    var body: some View {
        Text(text)
            .font(Theme.body(12, weight: .bold))
            .foregroundStyle(tone.text)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(tone.fill, in: Capsule())
    }
}

extension NLTradeOrder.Tone {
    var text: Color {
        switch self {
        case .neutral: AdminTone.neutral.text
        case .green: AdminTone.green.text
        case .blue: AdminTone.blue.text
        case .amber: AdminTone.amber.text
        case .red: Theme.danger
        }
    }

    var fill: Color {
        switch self {
        case .neutral: AdminTone.neutral.fill
        case .green: AdminTone.green.fill
        case .blue: AdminTone.blue.fill
        case .amber: AdminTone.amber.fill
        case .red: Theme.danger.opacity(0.1)
        }
    }
}

private struct TradeOrderSteps: View {
    let steps: [NLTradeOrder.Step]

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                VStack(spacing: 5) {
                    ZStack {
                        Circle().fill(fill(step.state))
                        if step.state == .done {
                            Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                        } else {
                            Text(verbatim: step.state == .disputed ? "!" : "\(index + 1)")
                                .font(Theme.body(11, weight: .bold))
                                .foregroundStyle(step.state == .waiting ? Theme.textMuted : .white)
                        }
                    }
                    .frame(width: 22, height: 22)
                    Text(step.title)
                        .font(Theme.body(12, weight: step.state == .waiting ? .regular : .semibold))
                        .foregroundStyle(step.state == .disputed ? Theme.danger : step.state == .waiting ? Theme.textMuted : Theme.text)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                .frame(maxWidth: .infinity)
                .overlay(alignment: .topLeading) {
                    if index > 0 {
                        GeometryReader { box in
                            Rectangle()
                                .fill(step.state == .waiting ? Theme.divider : Theme.accentFill)
                                .frame(width: max(0, box.size.width - 30), height: 2)
                                .offset(x: -(box.size.width - 30) / 2, y: 10)
                        }
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(AppString("订单进度"))
        .accessibilityValue(steps.last { $0.state != .waiting }?.title ?? "")
    }

    private func fill(_ state: NLTradeOrder.Step.State) -> Color {
        switch state {
        case .done: Theme.accentFill
        case .current: AdminTone.amber.text
        case .disputed: Theme.danger
        case .waiting: Theme.chip
        }
    }
}

struct TradeOrderCopyButton: View {
    let text: String
    @State private var copied = false

    var body: some View {
        Button {
            UIPasteboard.general.string = text
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(2))
                copied = false
            }
        } label: {
            Text(copied ? AppString("已复制") : AppString("复制"))
                .font(Theme.body(13, weight: .bold))
                .foregroundStyle(Theme.accent)
                .frame(minWidth: 44, minHeight: 32)
        }
        .buttonStyle(.pressable)
    }
}

struct TradeEvidenceThumb: View {
    let url: String

    var body: some View {
        CachedRemoteImage(url: nodelocSiteURL(url)) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            Theme.chip
        }
        .frame(width: 72, height: 72)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}
