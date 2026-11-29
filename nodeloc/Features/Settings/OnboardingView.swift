//
//  OnboardingView.swift
//  nodeloc
//

import SwiftUI

struct OnboardingView: View {
    @Environment(AppState.self) private var app

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            NodelocLogo()
                .padding(.bottom, 28)

            Text("Find your people.")
                .font(Theme.heading(30))
                .padding(.bottom, 8)
            Text("NODELOC is a home for every interest — pick a few Nodes to start your feed.")
                .font(Theme.body(14))
                .foregroundStyle(Theme.textSecondary)
                .padding(.bottom, 28)

            ScrollView {
                FlowLayout(spacing: 8) {
                    ForEach(SampleData.interestNames, id: \.self) { name in
                        interestChip(name)
                    }
                }
            }
            .scrollIndicators(.hidden)
            .frame(maxHeight: .infinity, alignment: .top)

            HStack {
                Text("\(app.interests.count) selected")
                    .font(Theme.body(12))
                    .foregroundStyle(Theme.textMuted)
                Spacer()
                Button("Continue") { app.onboardingDone = true }
                    .buttonStyle(PrimaryButtonStyle())
                    .frame(minWidth: 132)
                    .disabled(app.interests.isEmpty)
                    .opacity(app.interests.isEmpty ? 0.45 : 1)
            }
            .padding(.top, 20)
        }
        .padding(.horizontal, 24)
        .padding(.top, 24)
        .padding(.bottom, 32)
        .background(Theme.bg)
    }

    private func interestChip(_ name: String) -> some View {
        let selected = app.interests.contains(name)
        return Text(name)
            .font(Theme.body(13))
            .foregroundStyle(selected ? Theme.accent100 : Theme.text)
            .padding(.vertical, 9)
            .padding(.horizontal, 16)
            .background(selected ? Theme.accent800 : .clear, in: Capsule())
            .overlay {
                Capsule().strokeBorder(selected ? Theme.accent : Theme.divider, lineWidth: 1)
            }
            .contentShape(Capsule())
            .onTapGesture {
                withAnimation(.easeOut(duration: 0.15)) { app.toggleInterest(name) }
            }
    }
}

/// Simple wrapping flow layout for chips/tags.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    /// Horizontal alignment of each row. Defaults to `.leading` to preserve
    /// existing call sites; `.center` centers each wrapped row.
    var alignment: HorizontalAlignment = .leading
    /// Report the widest row rather than the whole proposed width, so a
    /// container (a chat bubble) is only as wide as what's in it.
    var hugsContent = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var rows: [[CGSize]] = [[]]
        var x: CGFloat = 0
        var widest: CGFloat = 0
        for sub in subviews {
            let size = sub.sizeThatFits(.unspecified)
            if x + size.width > maxWidth, !rows[rows.count - 1].isEmpty {
                rows.append([])
                x = 0
            }
            rows[rows.count - 1].append(size)
            widest = max(widest, x + size.width)
            x += size.width + spacing
        }
        let height = rows.reduce(CGFloat(0)) { acc, row in
            acc + (row.map(\.height).max() ?? 0) + spacing
        } - (rows.isEmpty ? 0 : spacing)
        if hugsContent { return CGSize(width: min(widest, maxWidth), height: max(height, 0)) }
        return CGSize(width: maxWidth == .infinity ? x : maxWidth, height: max(height, 0))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(maxWidth: bounds.width, subviews: subviews) {
            let rowWidth = row.reduce(CGFloat(0)) { $0 + subviews[$1].sizeThatFits(.unspecified).width }
                + spacing * CGFloat(max(0, row.count - 1))
            var x = bounds.minX
            switch alignment {
            case .center: x += (bounds.width - rowWidth) / 2
            case .trailing: x += bounds.width - rowWidth
            default: break
            }
            var rowHeight: CGFloat = 0
            for index in row {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + spacing
                rowHeight = max(rowHeight, size.height)
            }
            y += rowHeight + spacing
        }
    }

    private func rows(maxWidth: CGFloat, subviews: Subviews) -> [[Int]] {
        var rows: [[Int]] = [[]]
        var x: CGFloat = 0
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            if x + size.width > maxWidth, !rows[rows.count - 1].isEmpty {
                rows.append([])
                x = 0
            }
            rows[rows.count - 1].append(index)
            x += size.width + spacing
        }
        return rows
    }
}
