//
//  FeedSpecialStrip.swift
//  nodeloc
//
//  Topic lists mark a topic that carries a lottery, poll, red envelope or
//  trade (designs App-iOS-FeedSp, -FeedSpCard, -FeedSpCompact): a tinted strip
//  under the title in the 展开 and 卡片 rows, a small pill on the 紧凑 meta
//  line, grey once it has ended.
//
//  The list API's `special` says only which kind, open or ended, and its time
//  (draw, expiry, close). The design's counts — prizes and entrants, votes and
//  the leading option, envelope amount and how many are left, a trade's side,
//  price and interest, and the progress bars built from them — are not in the
//  list, so the strip shows what is known and nothing made up.
//

import SwiftUI

struct TopicSpecial: Hashable {
    enum Kind: String { case lottery, poll, redEnvelope = "red_envelope", trade }

    let kind: Kind
    let isOpen: Bool
    /// The lottery's draw, the envelope's expiry, the poll's close.
    let at: Date?

    init?(_ dto: NLTopicSpecial?) {
        guard let dto, let kind = Kind(rawValue: dto.kind) else { return nil }
        self.kind = kind
        isOpen = dto.status != "ended"
        at = DiscourseFormat.date(dto.at)
    }

    var name: String {
        switch kind {
        case .lottery: AppString("抽奖")
        case .poll: AppString("投票")
        case .redEnvelope: AppString("红包")
        case .trade: AppString("交易")
        }
    }

    var symbol: String {
        switch kind {
        case .lottery: "gift"
        case .poll: "chart.bar"
        case .redEnvelope: "banknote"
        case .trade: "arrow.left.arrow.right"
        }
    }

    /// Ended, in each kind's own word.
    private var endedText: String {
        switch kind {
        case .poll: AppString("已截止")
        default: AppString("已结束")
        }
    }

    /// Time left until `at`, nil when there is none or it has passed.
    /// `coarse` keeps only the largest unit, for the 紧凑 pill.
    private func remaining(coarse: Bool = false) -> String? {
        guard let at else { return nil }
        let seconds = Int(at.timeIntervalSinceNow)
        guard seconds > 0 else { return nil }
        let days = seconds / 86_400, hours = seconds % 86_400 / 3_600, minutes = seconds % 3_600 / 60
        if days > 0 { return hours > 0 && !coarse ? AppString("\(days) 天 \(hours) 小时") : AppString("\(days) 天") }
        if hours > 0 { return AppString("\(hours) 小时") }
        return AppString("\(max(minutes, 1)) 分钟")
    }

    /// The strip's second line.
    var detail: String {
        guard isOpen else { return endedText }
        switch kind {
        case .lottery:
            return remaining().map { AppString("还剩 \($0) 开奖") } ?? AppString("进行中")
        case .poll:
            return remaining().map { AppString("还剩 \($0) 截止") } ?? AppString("进行中")
        case .redEnvelope:
            return remaining().map { AppString("还剩 \($0) 过期") } ?? AppString("进行中")
        case .trade:
            return AppString("担保交易 · 进行中")
        }
    }

    /// The 紧凑 pill: "抽奖 · 还剩 2 天".
    var pillText: String {
        guard isOpen else { return "\(name) · \(endedText)" }
        if kind != .trade, let remaining = remaining(coarse: true) {
            return AppString("\(name) · 还剩 \(remaining)")
        }
        return AppString("\(name) · 进行中")
    }

    var action: String {
        guard isOpen else { return AppString("查看") }
        switch kind {
        case .lottery: return AppString("去参加")
        case .poll: return AppString("去投票")
        case .redEnvelope: return AppString("去领")
        case .trade: return AppString("查看")
        }
    }

    /// The design's tints; grey once ended.
    var fill: Color {
        guard isOpen else { return Theme.neutral300 }
        switch kind {
        case .lottery: return Color(light: 0xFDEBDD, dark: 0x33241A)
        case .poll: return Color(light: 0xE4EEFF, dark: 0x1A2638)
        case .redEnvelope: return Color(light: 0xFDE7E4, dark: 0x351D1B)
        case .trade: return Color(light: 0xE3F4EC, dark: 0x133D31)
        }
    }

    var ink: Color {
        guard isOpen else { return Theme.textMuted }
        switch kind {
        case .lottery: return Color(light: 0x8A3A00, dark: 0xF5BD8C)
        case .poll: return Color(light: 0x1F4E9A, dark: 0x9CC0FF)
        case .redEnvelope: return Color(light: 0xA1271B, dark: 0xFF9C90)
        case .trade: return Color(light: 0x00573B, dark: 0x7BEBC5)
        }
    }
}

/// The strip under the title (展开 and 卡片). The button opens the topic,
/// where the lottery / poll / envelope / trade itself is.
struct FeedSpecialStrip: View {
    let special: TopicSpecial
    let onOpen: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: special.symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(special.ink)
                .frame(width: 30, height: 30)
                .background(Theme.bg, in: Circle())
            VStack(alignment: .leading, spacing: 0) {
                Text(special.name)
                    .font(Theme.body(13, weight: .bold))
                    .foregroundStyle(special.ink)
                Text(special.detail)
                    .font(Theme.body(12))
                    .foregroundStyle(Theme.textMuted)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: onOpen) {
                Text(special.action)
                    .font(Theme.body(13, weight: .bold))
                    .foregroundStyle(special.ink)
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(Theme.bg, in: Capsule())
            }
            .buttonStyle(.pressable)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 10)
        .background(special.fill, in: RoundedRectangle(cornerRadius: Theme.cornerMedium, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// The 紧凑 meta line's pill.
struct FeedSpecialPill: View {
    let special: TopicSpecial

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: special.symbol)
                .font(.system(size: 10, weight: .bold))
            Text(special.pillText)
        }
        .font(Theme.body(12, weight: .bold))
        .foregroundStyle(special.ink)
        .padding(.horizontal, 7)
        .frame(height: 18)
        .background(special.fill, in: Capsule())
        .lineLimit(1)
    }
}
