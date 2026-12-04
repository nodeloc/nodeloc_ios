//
//  GameHostingController.swift
//  nodeloc
//
//  The full-screen controller a game runs in (docs/game-container-design.md
//  §5.2): orientation from the manifest, status bar and home indicator
//  hidden, system edge gestures deferred (a swipe from the edge needs a second
//  swipe, so a card dragged to the edge doesn't send the app home), and the
//  screen kept awake.
//
//  Presented with UIKit rather than `fullScreenCover`: the system only asks
//  the presented controller itself for orientation, status bar and gesture
//  preferences, and a SwiftUI cover's controller can't be subclassed.
//

import SwiftUI
import UIKit

final class GameHostingController: UIHostingController<GameContainerView> {
    let session: GameSession
    private var orientationMask: UIInterfaceOrientationMask
    private var idleTimerWasDisabled = false

    init(session: GameSession) {
        self.session = session
        self.orientationMask = Self.mask(for: session.orientation)
        super.init(rootView: GameContainerView(session: session))
        modalPresentationStyle = .fullScreen
        modalPresentationCapturesStatusBarAppearance = true
        view.backgroundColor = .black
    }

    @available(*, unavailable)
    required dynamic init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    static func mask(for orientation: String?) -> UIInterfaceOrientationMask {
        switch orientation {
        case "landscape": return .landscape
        case "portrait": return .portrait
        default: return .allButUpsideDown
        }
    }

    // MARK: Presentation

    static func present(_ session: GameSession) {
        guard let root = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })?
            .keyWindow?.rootViewController
            ?? UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow?.rootViewController }).first
        else { return }
        let controller = GameHostingController(session: session)
        session.presenter = controller
        session.onOrientationChange = { [weak controller] orientation in
            controller?.apply(orientation: orientation)
        }
        session.onClose = { [weak controller] in
            controller?.dismissGame()
        }
        root.topmostPresented.present(controller, animated: true) {
            controller.apply(orientation: session.orientation)
            session.start()
        }
    }

    func apply(orientation: String?) {
        orientationMask = Self.mask(for: orientation)
        setNeedsUpdateOfSupportedInterfaceOrientations()
        setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        view.window?.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: orientationMask)) { _ in }
    }

    private func dismissGame() {
        let scene = view.window?.windowScene
        let presenter = presentingViewController
        dismiss(animated: true) {
            // Back to the portrait app (iPhone; iPad keeps whatever it was).
            guard UIDevice.current.userInterfaceIdiom == .phone else { return }
            presenter?.setNeedsUpdateOfSupportedInterfaceOrientations()
            scene?.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
        }
    }

    // MARK: Appearance

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { orientationMask }

    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation {
        orientationMask == .landscape ? .landscapeRight : .portrait
    }

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
        session.package?.manifest.deferSystemGestures == false ? [] : .all
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        idleTimerWasDisabled = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        setNeedsUpdateOfHomeIndicatorAutoHidden()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // Only when the game itself is leaving, not when a sheet covers it.
        if isBeingDismissed {
            UIApplication.shared.isIdleTimerDisabled = idleTimerWasDisabled
        }
    }
}
