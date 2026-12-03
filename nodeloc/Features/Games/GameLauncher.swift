//
//  GameLauncher.swift
//  nodeloc
//
//  Starting a game (docs/game-container-design.md §5.1): kill switch → the
//  declared-age gate → this game's consent → the container. The gates are the
//  mini apps' own (`MiniAppGate`, `MiniAppAgeGateSheet`,
//  `MiniAppConsentSheet`); the package is fetched inside the container, where
//  its progress shows on the loading screen.
//

import SwiftUI

@MainActor
@Observable
final class GameLauncher {
    var showsAgeGate = false
    var consentFor: DirectoryApp?
    /// An invite's room, kept through the consent sheet.
    private var pendingRoom: String?

    /// Consent is keyed by the approved scopes too, so a game that gains a
    /// scope asks again (guideline 4.7.3: consent for each new sharing).
    static func consentKey(for app: DirectoryApp) -> String {
        "game.\(app.slug).\((app.approvedScopes ?? []).sorted().joined(separator: ","))"
    }

    func launch(_ app: DirectoryApp, room: String? = nil) {
        guard FeatureFlags.shared.miniGamesEnabled else {
            ToastCenter.shared.show(AppString("小游戏暂时不可用"))
            return
        }
        guard MiniAppGate.isAgeSatisfied else {
            showsAgeGate = true
            return
        }
        guard MiniAppGate.hasConsented(to: Self.consentKey(for: app)) else {
            pendingRoom = room
            consentFor = app
            return
        }
        Self.open(app, backend: LiveGameBackend(), room: room)
    }

    func agreed(to app: DirectoryApp) {
        MiniAppGate.recordConsent(for: Self.consentKey(for: app))
        consentFor = nil
        let room = pendingRoom
        pendingRoom = nil
        // After the consent sheet has gone, so the container presents from a
        // settled stack.
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            Self.open(app, backend: LiveGameBackend(), room: room)
        }
    }

    /// Presents the container without any gate. Only `launch` and the debug
    /// harness call this.
    static func open(_ app: DirectoryApp, backend: GameBackend, room: String? = nil) {
        if GameSession.deliverInvite(slug: app.slug, room: room) { return }
        RecentAppsStore.shared.record(app)
        let session = GameSession(app: app, backend: backend, launchRoom: room)
        GameHostingController.present(session)
    }
}

extension View {
    /// The age and consent sheets a `GameLauncher` may raise.
    func gameLauncherSheets(_ launcher: GameLauncher) -> some View {
        modifier(GameLauncherSheets(launcher: launcher))
    }
}

private struct GameLauncherSheets: ViewModifier {
    @Bindable var launcher: GameLauncher

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $launcher.showsAgeGate) { MiniAppAgeGateSheet() }
            .sheet(item: $launcher.consentFor) { app in
                MiniAppConsentSheet(app: app) { launcher.agreed(to: app) }
            }
    }
}

/// Plain-language consent and about-sheet lines for the game scopes (§6.4,
/// §9.4, §10.5).
enum GameScopes {
    static var descriptions: [String: String] {
        [
            "game.identity": AppString("向游戏提供你的昵称和头像，以及只用于这个游戏的匿名编号"),
            "game.realtime": AppString("连接对局服务器与其他玩家实时对战，对局记录会用于反作弊"),
            "game.audio": AppString("播放游戏音效和背景音乐"),
            "game.haptics": AppString("使用震动反馈"),
            "game.share": AppString("通过站内聊天或系统分享面板邀请好友"),
            "game.energy.read": AppString("查看你的游戏能量余额，领取每日免费游戏能量"),
            "game.energy.stake": AppString("在你确认后，使用游戏能量参加门票场或下注场"),
            "game.energy.pay": AppString("在你确认后，使用游戏能量购买游戏内道具"),
            "game.storage": AppString("为你在云端保存游戏进度"),
        ]
    }
}
