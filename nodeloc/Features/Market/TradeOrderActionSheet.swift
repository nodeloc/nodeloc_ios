//
//  TradeOrderActionSheet.swift
//  nodeloc
//
//  What an order's step asks before it is taken: 发货, 确认收货, 取消, 申请平台介入,
//  补充说明, 撤销申请. Each says what happens to the money, and to whom; the
//  button at the bottom is the confirmation. A refusal is shown in the form,
//  with everything filled in still there.
//

import ImageIO
import PhotosUI
import SwiftUI

struct TradeOrderActionSheet: View {
    let order: NLTradeOrder
    let action: TradeOrderAction
    /// Returns why it couldn't be done, or nil to close.
    let onSubmit: (TradeOrderForm) async -> String?

    @Environment(\.dismiss) private var dismiss
    @State private var form: TradeOrderForm
    @State private var original: TradeOrderForm
    @State private var problem: String?
    @State private var sending = false
    @State private var picks: [PhotosPickerItem] = []
    @State private var uploading = false

    init(order: NLTradeOrder, action: TradeOrderAction, onSubmit: @escaping (TradeOrderForm) async -> String?) {
        self.order = order
        self.action = action
        self.onSubmit = onSubmit
        let form = TradeOrderForm(action: action, order: order)
        _form = State(initialValue: form)
        _original = State(initialValue: form)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(effect)
                        .font(Theme.body(15))
                        .fixedSize(horizontal: false, vertical: true)
                } header: {
                    Text(verbatim: "#\(order.id) · \(order.title)").textCase(nil)
                }
                if !reasons.isEmpty {
                    Section(AppString("原因")) {
                        ForEach(reasons) { reason in
                            Button {
                                form.reason = reason.id
                                problem = nil
                            } label: {
                                HStack {
                                    Text(reason.title).foregroundStyle(Theme.text)
                                    Spacer()
                                    if form.reason == reason.id {
                                        Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Theme.accent)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(form.reason == reason.id ? .isSelected : [])
                        }
                    }
                }
                if let limit = form.textLimit {
                    Section {
                        TextField(placeholder, text: $form.text, axis: .vertical)
                            .lineLimit(4...12)
                            .autocorrectionDisabled(action == .ship)
                            .textInputAutocapitalization(action == .ship ? .never : .sentences)
                            .privacySensitive(action == .ship)
                    } header: {
                        HStack {
                            Text(fieldTitle)
                            Spacer()
                            Text("\(form.count)/\(limit)").foregroundStyle(form.count > limit ? Theme.danger : Theme.textMuted)
                        }
                        .textCase(nil)
                    }
                }
                if takesImages { evidence }
            }
            .disabled(sending)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppString("再想想")) { dismiss() }.disabled(sending)
                }
            }
            .safeAreaInset(edge: .bottom) { confirm }
        }
        .formSheet()
        .interactiveDismissDisabled(sending || uploading || form != original)
        .onChange(of: form) { _, _ in problem = nil }
        .onChange(of: picks) { _, items in
            guard !items.isEmpty else { return }
            picks = []
            Task { await upload(items) }
        }
    }

    private var confirm: some View {
        VStack(spacing: 8) {
            if let problem {
                Text(problem)
                    .font(Theme.body(14))
                    .foregroundStyle(Theme.danger)
                    .multilineTextAlignment(.center)
            }
            Button(action: submit) {
                Group {
                    if sending { ProgressView().tint(.white) } else { Text(confirmTitle) }
                }
                .font(Theme.body(16, weight: .bold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 50)
                .background(action == .cancel ? Color(light: 0xC80001, dark: 0xB3261E) : Theme.accentFill, in: Capsule())
            }
            .buttonStyle(.pressable)
            .disabled(sending || uploading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func submit() {
        if let wrong = form.problem { problem = wrong; return }
        guard !sending else { return }
        sending = true
        Task {
            let refused = await onSubmit(form)
            sending = false
            if let refused { problem = refused } else { dismiss() }
        }
    }

    // MARK: Words

    private var title: String {
        switch action {
        case .ship: AppString("发货")
        case .confirm: AppString("确认收货")
        case .cancel: AppString("取消订单")
        case .dispute: AppString("申请平台介入")
        case .respond: AppString("补充说明或证据")
        case .withdrawDispute: AppString("撤销平台介入申请")
        case .pay, .remind: ""
        }
    }

    private var confirmTitle: String {
        switch action {
        case .ship: AppString("确认发货")
        case .confirm: AppString("确认收货，结算 \(TradeMoney.yuan(order.goodsCents))")
        case .cancel: order.status == "pending_payment" ? AppString("确认取消") : AppString("取消并退款 \(TradeMoney.yuan(order.paidCents))")
        case .dispute: AppString("提交申请")
        case .respond: AppString("提交")
        case .withdrawDispute: AppString("确认撤销")
        case .pay, .remind: ""
        }
    }

    private var effect: String {
        let seller = order.seller ?? ""
        let goods = TradeMoney.yuan(order.goodsCents)
        switch action {
        case .ship:
            return AppString("发货后买家会收到通知，订单不能再取消；买家确认收货后货款结算到你的余额。")
        case .confirm:
            return order.buyerPaysFee == true
                ? AppString("确认后货款 \(goods) 全额结算给卖家 u/\(seller)（手续费你付款时已另付），无法撤回。请先确认交付的东西能正常使用。")
                : AppString("确认后 \(goods) 扣除 \(order.feePercent ?? 0)% 手续费，结算给卖家 u/\(seller)，无法撤回。请先确认交付的东西能正常使用。")
        case .cancel:
            if order.status == "pending_payment" { return AppString("还没付款，取消后订单直接关闭。") }
            let paid = TradeMoney.yuan(order.paidCents)
            return order.isSeller
                ? AppString("已付款的 \(paid) 会全额原路退回给买家（USDT 付的由平台线下退还），不收手续费。")
                : AppString("已付款的 \(paid) 会全额原路退回给你（USDT 付的由平台线下退还），不收手续费。")
        case .dispute:
            let fee = TradeMoney.yuan(TradeMoney.fee(on: order.goodsCents, percent: order.disputeFeePercent ?? 0))
            return AppString("申请后订单冻结，不再自动结算或退款。处理时先从买家付的 \(TradeMoney.yuan(order.paidCents)) 里扣 \(order.disputeFeePercent ?? 0)% 纠纷手续费（\(fee)），剩下的全额给卖家、全额退给买家或者按比例分。")
        case .respond:
            return order.disputeIsMine
                ? AppString("补充申请时没写到的情况或证据，管理员处理时会一起看；处理之前可以改。")
                : AppString("对方申请了平台介入。写下你这边的情况，管理员处理时会一起看；处理之前可以改。")
        case .withdrawDispute:
            let stage = order.dispute?.fromStatus == "shipped" ? AppString("已发货") : AppString("待发货")
            return AppString("撤销后订单恢复为「\(stage)」，照常往下走；这一步的期限顺延纠纷占用的时间。对方会收到通知。之后有问题还可以再申请介入。")
        case .pay, .remind:
            return ""
        }
    }

    private var reasons: [TradeReason] {
        switch action {
        case .cancel: TradeReason.cancel(seller: order.isSeller)
        case .dispute: TradeReason.dispute
        default: []
        }
    }

    private var fieldTitle: String {
        switch action {
        case .ship: AppString("交付信息（可选）")
        case .dispute: form.reason == TradeReason.other ? AppString("具体情况") : AppString("具体情况（可选）")
        default: AppString("补充说明")
        }
    }

    private var placeholder: String {
        action == .ship
            ? AppString("卡密、账号、推送码、物流单号……只有买家和处理纠纷的管理员能看到")
            : AppString("写清楚发生了什么，平台会结合双方说明和聊天记录判断")
    }

    // MARK: Evidence

    private var takesImages: Bool { action == .dispute || action == .respond }

    private var evidence: some View {
        Section {
            if !form.images.isEmpty {
                FlowLayout(spacing: 10) {
                    ForEach(Array(form.images.enumerated()), id: \.element.id) { index, image in
                        TradeEvidenceThumb(url: image.url)
                            .overlay(alignment: .topTrailing) {
                                Button { form.images.removeAll { $0.id == image.id } } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 22))
                                        .symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, .black.opacity(0.6))
                                        .frame(width: 36, height: 36, alignment: .topTrailing)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(AppString("去掉截图 \(index + 1)"))
                            }
                    }
                }
            }
            if uploading {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(AppString("正在上传截图…")).foregroundStyle(Theme.textMuted)
                }
            } else if form.images.count < TradeOrderForm.imageLimit {
                PhotosPicker(selection: $picks, maxSelectionCount: TradeOrderForm.imageLimit - form.images.count, matching: .images) {
                    Label(AppString("上传截图或聊天记录"), systemImage: "photo.badge.plus")
                }
            }
        } header: {
            Text(AppString("截图（\(form.images.count)/\(TradeOrderForm.imageLimit)）")).textCase(nil)
        }
    }

    /// The server keeps the original, and the other side can open it: where a
    /// photo was taken stays out of it. Nil when it can't be taken out.
    @concurrent
    nonisolated private static func withoutLocation(_ data: Data) async -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let type = CGImageSourceGetType(source),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              properties[kCGImagePropertyGPSDictionary] != nil else { return data }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, type, 1, nil) else { return nil }
        // Written anew rather than copied with the location excluded: that copy
        // loses a JPEG's rotation and leaves the location in a HEIC.
        let options: [CFString: Any] = [kCGImagePropertyGPSDictionary: kCFNull as Any, kCGImageDestinationLossyCompressionQuality: 0.9]
        CGImageDestinationAddImageFromSource(destination, source, 0, options as CFDictionary)
        guard CGImageDestinationFinalize(destination), out.length > 0 else { return nil }
        return out as Data
    }

    private func upload(_ items: [PhotosPickerItem]) async {
        uploading = true
        defer { uploading = false }
        for item in items where form.images.count < TradeOrderForm.imageLimit {
            do {
                guard let picked = try await item.loadTransferable(type: Data.self), !picked.isEmpty else {
                    throw ComposeUploadError.encodingFailed
                }
                guard let data = await Self.withoutLocation(picked) else { throw ComposeUploadError.encodingFailed }
                let type = item.supportedContentTypes.first { $0.conforms(to: .image) } ?? .jpeg
                let name = "evidence-\(UUID().uuidString).\(type.preferredFilenameExtension ?? "jpg")"
                let mime = type.preferredMIMEType ?? "image/jpeg"
                let client = DiscourseClient()
                let sent = try await ComposeUploadQueue.shared.run {
                    try await client.uploadComposerMedia(data: data, fileName: name, mimeType: mime)
                }
                // The same picture again answers with the same file.
                if let url = sent.url, !form.images.contains(where: { $0.id == sent.id }) {
                    form.images.append(NLTradeOrder.Image(id: sent.id, url: url))
                }
            } catch {
                problem = ComposeStore.uploadFailureText(error)
                return
            }
        }
    }
}
