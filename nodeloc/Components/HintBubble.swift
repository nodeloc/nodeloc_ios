//
//  HintBubble.swift
//  nodeloc
//
//  A one-line dark bubble pointing at the control it belongs to. The system
//  popover can't be this small: its glass chrome is never less than 68 pt
//  high, and it keeps a light rim and arrow around whatever fill it is given.
//
//  Drawn in the window, so list rows don't clip it and bars don't cover it.
//

import SwiftUI
import UIKit

extension View {
    /// Shows `text` in a bubble under this view, or above it when there is no
    /// room. A tap elsewhere closes it and does nothing else; a scroll closes
    /// it and scrolls.
    func hintBubble(_ text: String, isPresented: Binding<Bool>) -> some View {
        background { HintBubbleAnchor(text: text, isPresented: isPresented) }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { _ in
                // The page moved under it without a touch.
                if isPresented.wrappedValue { isPresented.wrappedValue = false }
            }
    }
}

private struct HintBubbleAnchor: UIViewRepresentable {
    let text: String
    @Binding var isPresented: Bool

    func makeUIView(context: Context) -> HintBubbleAnchorView { HintBubbleAnchorView() }

    func updateUIView(_ view: HintBubbleAnchorView, context: Context) {
        view.onDismiss = { isPresented = false }
        if isPresented { view.show(text) } else { view.hide() }
    }

    static func dismantleUIView(_ view: HintBubbleAnchorView, coordinator: ()) { view.hide() }
}

private final class HintBubbleAnchorView: UIView, UIGestureRecognizerDelegate {
    var onDismiss: () -> Void = {}
    private var bubble: HintBubbleView?
    private var outsideTouch: OutsideTouchRecognizer?

    func show(_ text: String) {
        guard bubble == nil, let window else { return }
        let bubble = HintBubbleView(text: text, pointingAt: convert(bounds, to: window), in: window)
        window.addSubview(bubble)
        bubble.alpha = 0
        UIView.animate(withDuration: 0.15) { bubble.alpha = 1 }
        self.bubble = bubble

        let touch = OutsideTouchRecognizer(target: nil, action: nil)
        touch.onTouch = { [weak self] in self?.onDismiss() }
        touch.delegate = self
        window.addGestureRecognizer(touch)
        outsideTouch = touch
    }

    func hide() {
        if let outsideTouch { outsideTouch.view?.removeGestureRecognizer(outsideTouch) }
        outsideTouch = nil
        guard let bubble else { return }
        self.bubble = nil
        UIView.animate(withDuration: 0.12) { bubble.alpha = 0 } completion: { _ in bubble.removeFromSuperview() }
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        guard newWindow == nil, bubble != nil else { return }
        hide()
        // Not while SwiftUI is taking the view down.
        DispatchQueue.main.async { [onDismiss] in onDismiss() }
    }

    /// The control itself toggles the bubble.
    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        !bounds.contains(touch.location(in: self))
    }

    /// Taps wait for this one, so the tap that closes the bubble doesn't also
    /// open what is under it. A drag fails it at once and scrolls.
    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        true
    }
}

/// Recognises a tap anywhere; reports a drag or a long press too, but leaves
/// those to whatever they were meant for.
private final class OutsideTouchRecognizer: UIGestureRecognizer {
    var onTouch: () -> Void = {}
    private var start: (point: CGPoint, time: TimeInterval)?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard start == nil, let touch = touches.first, numberOfTouches == 1 else { return finish(.failed) }
        start = (touch.location(in: view), touch.timestamp)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let start, let point = touches.first?.location(in: view) else { return }
        if hypot(point.x - start.point.x, point.y - start.point.y) > 6 { finish(.failed) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let start, let touch = touches.first else { return finish(.failed) }
        finish(touch.timestamp - start.time < 0.5 ? .ended : .failed)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { finish(.cancelled) }

    override func reset() { start = nil }

    private func finish(_ state: UIGestureRecognizer.State) {
        guard self.state == .possible else { return }
        self.state = state
        // After the touch is dealt with: closing removes this recogniser.
        DispatchQueue.main.async { [onTouch] in onTouch() }
    }
}

private final class HintBubbleView: UIView {
    private static let height: CGFloat = 28
    private static let arrow = CGSize(width: 12, height: 6)
    private static let margin: CGFloat = 10
    private static let padding: CGFloat = 10
    private static let corner: CGFloat = 8

    init(text: String, pointingAt anchor: CGRect, in window: UIWindow) {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        // The control's own label says the same.
        accessibilityElementsHidden = true

        // The web's `.nl-dev::after`, inverted on a dark page.
        let isDark = window.traitCollection.userInterfaceStyle == .dark
        let ink = UIColor(red: 0x0B / 255, green: 0x1F / 255, blue: 0x18 / 255, alpha: 1)
        let label = UILabel()
        label.text = text
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = isDark ? ink : .white
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.8
        label.baselineAdjustment = .alignCenters
        label.lineBreakMode = .byTruncatingMiddle
        addSubview(label)

        let room = window.bounds.inset(by: window.safeAreaInsets).insetBy(dx: Self.margin, dy: 0)
        let width = min(ceil(label.intrinsicContentSize.width) + Self.padding * 2, room.width)
        let x = min(max(anchor.midX - width / 2, room.minX), room.maxX - width)
        let total = Self.height + Self.arrow.height
        let isBelow = anchor.maxY + total <= room.maxY
        frame = CGRect(x: x, y: isBelow ? anchor.maxY : anchor.minY - total, width: width, height: total)

        let body = CGRect(x: 0, y: isBelow ? Self.arrow.height : 0, width: width, height: Self.height)
        label.frame = body.insetBy(dx: Self.padding, dy: 0)

        let reach = Self.corner + Self.arrow.width / 2
        let tip = min(max(anchor.midX - x, reach), width - reach)
        let base = isBelow ? body.minY : body.maxY
        let path = UIBezierPath(roundedRect: body, cornerRadius: Self.corner)
        let pointer = UIBezierPath()
        pointer.move(to: CGPoint(x: tip - Self.arrow.width / 2, y: base))
        pointer.addLine(to: CGPoint(x: tip, y: isBelow ? 0 : total))
        pointer.addLine(to: CGPoint(x: tip + Self.arrow.width / 2, y: base))
        pointer.close()
        let fill = isDark ? UIColor(red: 0xE6 / 255, green: 0xE9 / 255, blue: 0xEB / 255, alpha: 1) : ink
        for outline in [pointer, path] {
            let part = CAShapeLayer()
            part.path = outline.cgPath
            part.fillColor = fill.cgColor
            layer.insertSublayer(part, at: 0)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
