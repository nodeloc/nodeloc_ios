//
//  TradeSheet.swift
//  nodeloc
//
//  交易 on a new topic: 我要卖 (price, stock, delivery, bargaining, who bears
//  the fee) or 我要买 (budget, how many), the same fields, limits and defaults
//  as the web's. The topic's own text is the description. The seller's card
//  opens the same form to change a trade that is already up.
//

import SwiftUI

struct TradeSheet: View {
    enum Mode: Equatable {
        /// Attaching to a topic being written.
        case compose(attached: Bool)
        /// Changing a published one; its kind stays once anyone has dealt on it.
        case edit(kindLocked: Bool)
    }

    let initial: TradeDraft
    /// 成交手续费 for this seller; nil when it couldn't be read.
    let feePercent: Int?
    let mode: Mode
    /// 移除, for an attached one.
    var onRemove: (() -> Void)?
    /// Returns why it couldn't be saved, or nil to close.
    let onConfirm: (TradeDraft) async -> String?

    @Environment(\.dismiss) private var dismiss
    @State private var draft = TradeDraft()
    @State private var loaded = false
    @State private var saving = false
    @State private var errorText: String?

    private var isEditing: Bool {
        if case .edit = mode { true } else { false }
    }

    private var kindLocked: Bool { mode == .edit(kindLocked: true) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(AppString("交易类型"), selection: $draft.isSell) {
                        Text(AppString("我要卖")).tag(true)
                        Text(AppString("我要买")).tag(false)
                    }
                    .pickerStyle(.segmented)
                    .disabled(kindLocked)

                    LabeledContent(draft.isSell ? AppString("单价（元）") : AppString("预算（元 / 件）")) {
                        TextField(
                            draft.isSell ? AppString("至少 1 元") : AppString("不填就是不限"),
                            text: draft.isSell ? $draft.price : $draft.budget
                        )
                        .keyboardType(.decimalPad)
                        .multilineTextAlignment(.trailing)
                    }
                    LabeledContent(draft.isSell ? AppString("数量（库存）") : AppString("数量")) {
                        HStack(spacing: 10) {
                            TextField("", text: $draft.quantity)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                            Stepper(AppString("数量"), value: quantity, in: TradeMoney.quantityRange)
                                .labelsHidden()
                        }
                    }
                } footer: {
                    if let problem {
                        Text(problem).foregroundStyle(Theme.danger)
                    }
                }

                if draft.isSell {
                    Section {
                        ScrollView(.horizontal) {
                            HStack(spacing: 8) {
                                ForEach(TradeDraft.deliveryPresets, id: \.self) { way in
                                    Button { draft.delivery = way } label: {
                                        EnergyFilterChip(title: Self.presetTitle(way), isSelected: draft.delivery == way)
                                    }
                                    .buttonStyle(.pressable)
                                }
                            }
                        }
                        .scrollIndicators(.hidden)
                        TextField(AppString("例如：付款后 24 小时内私信发卡密"), text: $draft.delivery, axis: .vertical)
                            .lineLimit(1...4)
                    } header: {
                        Text(AppString("交付方式"))
                    } footer: {
                        Text(AppString("公开显示在交易卡片上，可以不填，最多 200 个字。"))
                    }

                    Section {
                        Toggle(isOn: $draft.allowBargain) {
                            label(AppString("允许砍价"), AppString("买家可以出更低的价，你同意后对方再付款；砍价公开显示在交易卡片上"))
                        }
                        Toggle(isOn: $draft.sellerPaysFee) {
                            label(AppString("承担手续费"), feeExplanation)
                        }
                    }
                }

                Section {
                    LabeledContent(totalTitle) {
                        Text(total ?? "—")
                            .font(Theme.body(17, weight: .bold))
                            .foregroundStyle(Theme.text)
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(guarantee)
                        if isEditing {
                            Text(AppString("已经下的订单不受影响；改了价格或关掉砍价，还在等的出价会全部作废。"))
                        }
                        if let errorText {
                            Text(errorText).foregroundStyle(Theme.danger)
                        }
                    }
                }
            }
            .navigationTitle(isEditing ? AppString("修改交易") : AppString("交易"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppString("取消")) { dismiss() }
                }
                PrimaryToolbarAction(
                    title: isEditing ? AppString("保存") : AppString("添加"),
                    isEnabled: draft.validationError == nil,
                    isWorking: saving,
                    action: confirm
                )
                if mode == .compose(attached: true), let onRemove {
                    ToolbarItem(placement: .destructiveAction) {
                        Button(AppString("移除"), role: .destructive) {
                            onRemove()
                            dismiss()
                        }
                    }
                }
            }
            .onAppear {
                guard !loaded else { return }
                loaded = true
                draft = initial
            }
            .interactiveDismissDisabled(saving)
        }
    }

    private func confirm() {
        saving = true
        errorText = nil
        Task {
            errorText = await onConfirm(draft)
            saving = false
            if errorText == nil { dismiss() }
        }
    }

    /// Nothing is wrong yet with a price nobody has typed.
    private var problem: String? {
        if draft.isSell, draft.price.trimmingCharacters(in: .whitespaces).isEmpty { return nil }
        return draft.validationError
    }

    private var quantity: Binding<Int> {
        Binding(get: { draft.count ?? 1 }, set: { draft.quantity = "\($0)" })
    }

    private func label(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(detail)
                .font(Theme.body(12))
                .foregroundStyle(Theme.textMuted)
        }
    }

    static func presetTitle(_ way: String) -> String {
        switch way {
        case "自动发货": AppString("自动发货")
        case "手动发货": AppString("手动发货")
        case "线下交付": AppString("线下交付")
        default: way
        }
    }

    // MARK: Fee

    private var feeExplanation: String {
        guard let feePercent else { return AppString("打开：成交时从货款里扣手续费；关闭：买家付款时另付，你拿全额货款") }
        return AppString("打开：成交时从货款里扣 \(feePercent)%；关闭：买家付款时另付 \(feePercent)%，你拿全额货款")
    }

    private var totalTitle: String {
        if !draft.isSell { return AppString("全部买入需要支付") }
        if !draft.sellerPaysFee { return AppString("全部卖出到手（手续费由买家另付）") }
        guard let feePercent else { return AppString("全部卖出，未扣手续费") }
        return AppString("全部卖出，扣 \(feePercent)% 手续费后到手")
    }

    private var total: String? {
        guard draft.validationError == nil, let cents = draft.unitCents, cents > 0, let count = draft.count else { return nil }
        let goods = cents * count
        guard draft.isSell, draft.sellerPaysFee else { return TradeMoney.yuan(goods) }
        return TradeMoney.yuan(goods - TradeMoney.fee(on: goods, percent: feePercent ?? 0))
    }

    private var guarantee: String {
        if !draft.isSell {
            return AppString("卖家在帖子下面报价，你选中一个报价并用人民币付款，钱由平台代收；卖家发货、你确认收货后才结算给卖家。")
        }
        return draft.sellerPaysFee
            ? AppString("平台担保：买家付款后钱由平台代收，确认收货后扣除手续费结算给你。")
            : AppString("平台担保：买家付款后钱由平台代收，付款时另付手续费；确认收货后货款全额结算给你。")
    }
}

/// The attached trade in the composer.
struct TradeChip: View {
    let draft: TradeDraft
    let onTap: () -> Void
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onTap) {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(Theme.body(14, weight: .semibold))
                            .foregroundStyle(Theme.text)
                            .lineLimit(1)
                        Text(detail)
                            .font(Theme.body(11))
                            .foregroundStyle(Theme.textMuted)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Theme.textMuted)
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(AppString("移除"))
        }
        .padding(12)
        .background(Theme.bg, in: RoundedRectangle(cornerRadius: Theme.cornerLarge, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.cornerLarge, style: .continuous)
                .strokeBorder(Theme.divider, lineWidth: 1.2)
        }
    }

    private var title: String {
        let count = draft.count ?? 1
        let cents = draft.unitCents ?? 0
        if draft.isSell { return AppString("出售 · \(TradeMoney.yuan(cents)) × \(count)") }
        return cents > 0 ? AppString("求购 · \(TradeMoney.yuan(cents)) × \(count)") : AppString("求购 · \(count) 件")
    }

    private var detail: String {
        var parts: [String] = []
        if draft.isSell {
            let delivery = draft.delivery.trimmingCharacters(in: .whitespacesAndNewlines)
            if !delivery.isEmpty { parts.append(TradeSheet.presetTitle(delivery)) }
            if draft.allowBargain { parts.append(AppString("可议价")) }
            if !draft.sellerPaysFee { parts.append(AppString("买家付手续费")) }
        }
        parts.append(AppString("平台担保"))
        return parts.joined(separator: " · ")
    }
}
