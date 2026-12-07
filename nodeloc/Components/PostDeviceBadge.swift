//
//  PostDeviceBadge.swift
//  nodeloc
//
//  发帖设备: the small phone after a post's time on posts an app sent with a
//  verified device proof — the web's `.nl-dev`. A tap shows what sent it in a
//  small bubble: 「通过 nodeloc iOS App 发布 · iPhone 16 Pro · iOS 18.2」.
//

import SwiftUI

extension PostedVia {
    /// The bubble's text, the same sentence the web's tooltip reads.
    var summary: String {
        platform == "ios"
            ? String(localized: "通过 nodeloc iOS App 发布 · \(deviceModel) · \(osVersion)")
            : String(localized: "通过 nodeloc Android App 发布 · \(deviceModel) · \(osVersion)")
    }
}

/// `· 📱` after the time, or nothing for a web post. `separator` is false
/// where the caller already wrote its own dot.
struct PostDeviceBadge: View {
    let via: PostedVia?
    var separator = true
    @State private var showing = false

    var body: some View {
        if let via {
            HStack(spacing: 6) {
                if separator {
                    Text("·")
                        .font(Theme.body(12))
                        .foregroundStyle(Theme.textFaint)
                        .accessibilityHidden(true)
                }
                Button {
                    showing.toggle()
                } label: {
                    PhoneGlyph()
                        .stroke(style: StrokeStyle(lineWidth: 2.2 * 14 / 24, lineCap: .round, lineJoin: .round))
                        .frame(width: 14, height: 14)
                        .foregroundStyle(showing ? Theme.text : Theme.textFaint)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, -4)
                .accessibilityLabel(via.summary)
                .popover(isPresented: $showing, arrowEdge: .top) {
                    Text(via.summary)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .presentationCompactAdaptation(.popover)
                        .presentationBackground(Color(red: 0x0B / 255, green: 0x1F / 255, blue: 0x18 / 255))
                }
            }
        }
    }
}

/// The web's 24×24 outline phone: a rect (6.5, 2.5, 11×19, r 2.5) and the
/// home bar (10.5, 18.5 → 13.5, 18.5), scaled to the frame.
struct PhoneGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height) / 24
        let o = CGPoint(x: rect.midX - 12 * s, y: rect.midY - 12 * s)
        var path = Path()
        path.addRoundedRect(
            in: CGRect(x: o.x + 6.5 * s, y: o.y + 2.5 * s, width: 11 * s, height: 19 * s),
            cornerSize: CGSize(width: 2.5 * s, height: 2.5 * s)
        )
        path.move(to: CGPoint(x: o.x + 10.5 * s, y: o.y + 18.5 * s))
        path.addLine(to: CGPoint(x: o.x + 13.5 * s, y: o.y + 18.5 * s))
        return path
    }
}
