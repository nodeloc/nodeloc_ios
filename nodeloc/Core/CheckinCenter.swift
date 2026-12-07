import Foundation
import UIKit

/// The one answer to "has this account checked in today?" for every place
/// that offers 签到: the profile's top bar, the 能量 balance card and the
/// 财富榜 side card.
///
/// Each of those used to keep its own copy and post on its own, so checking
/// in on the 能量 page left the profile's button live (it then said 今天已签到
/// when tapped) and the streak stayed where it was until a reload. They all
/// read and act through here now.
///
/// Days are counted the backend's way, in Beijing time (`CheckinDay`), and
/// the state is re-read when that day turns over with the app open.
@MainActor
@Observable
final class CheckinCenter {
    static let shared = CheckinCenter()

    /// `GET /api/v1/checkin` for `owner`, on `stateDay`.
    private(set) var state: NLCheckinState?
    private(set) var isCheckingIn = false
    private var owner: String?
    private var stateDay: String?
    private var loadedAt: Date?
    private var loading: Task<Void, Never>?
    private var rollover: Task<Void, Never>?

    private let client = DiscourseClient()
    private let haptics = UINotificationFeedbackGenerator()

    private init() {
        scheduleRollover()
    }

    // MARK: Reading

    /// The state for whoever is signed in now, on today's check-in day.
    /// Nil until the server has answered for them today.
    var current: NLCheckinState? {
        guard let username = DiscourseAuth.shared.username, owner == username,
              stateDay == CheckinDay.key() else { return nil }
        return state
    }

    /// The server's answer when there is one, the device's memory otherwise,
    /// so the top-bar button is right before any request comes back.
    var hasCheckedInToday: Bool {
        guard let username = DiscourseAuth.shared.username else { return false }
        if let current { return current.checkedInToday }
        return Self.remembered(username: username)
    }

    /// Asks the server again. Without `force`, an answer younger than a
    /// minute for the same reader and day is kept: the profile, the 能量 page
    /// and coming back to the app all ask, often within the same second.
    func refresh(force: Bool = false) async {
        guard let username = DiscourseAuth.shared.username, DiscourseAuth.shared.isAuthenticated else {
            clear()
            return
        }
        if !force, current != nil, let loadedAt, Date().timeIntervalSince(loadedAt) < 60 { return }
        if let loading {
            await loading.value
            if !force { return }
        }
        let task = Task { [client] in
            let day = CheckinDay.key()
            guard let fresh = try? await client.checkinState(),
                  DiscourseAuth.shared.username == username else { return }
            self.apply(fresh, username: username, day: day)
        }
        loading = task
        await task.value
        loading = nil
    }

    /// What the profile's aggregate payload said, which carries only the
    /// yes / no. It updates the full state when there is one for today.
    func noteCheckedInToday(_ checkedIn: Bool, username: String) {
        if checkedIn {
            Self.remember(username: username, day: nil)
        } else if Self.remembered(username: username) {
            // The server knows better than this device's memory.
            UserDefaults.standard.removeObject(forKey: Self.key(username: username))
        }
        guard let state = current, owner == username, state.checkedInToday != checkedIn else { return }
        self.state = state.with(checkedInToday: checkedIn)
    }

    // MARK: Checking in

    /// Posts today's check-in. Returns the server's answer when there was
    /// one, so a caller can update a balance it shows; the toast, the haptic
    /// and the shared state are handled here.
    @discardableResult
    func checkIn() async -> CheckinResponse? {
        guard !isCheckingIn, let username = DiscourseAuth.shared.username else { return nil }
        isCheckingIn = true
        defer { isCheckingIn = false }
        haptics.prepare()
        let response: CheckinResponse
        do {
            response = try await client.checkIn()
        } catch {
            haptics.notificationOccurred(.error)
            ToastCenter.shared.show(AppString("签到失败：\(Self.reason(error))"))
            return nil
        }
        guard DiscourseAuth.shared.username == username else { return response }

        let day = response.userDate ?? CheckinDay.key()
        Self.remember(username: username, day: day)
        if response.success == true {
            let claimed = markClaimed(username: username, day: day)
            haptics.notificationOccurred(.success)
            ToastCenter.shared.show(Self.successToast(response, streak: claimed?.streak))
        } else {
            // Done on another device, or on the web: not an error.
            markClaimed(username: username, day: day)
            ToastCenter.shared.show(response.message.flatMap { $0.isEmpty ? nil : $0 } ?? AppString("今天已签到"))
        }
        // The server's own streak, total and day list, behind the guess above.
        Task { await refresh(force: true) }
        return response
    }

    // MARK: Internals

    private func apply(_ fresh: NLCheckinState, username: String, day: String) {
        state = fresh
        owner = username
        stateDay = day
        loadedAt = Date()
        if fresh.checkedInToday { Self.remember(username: username, day: day) }
    }

    /// Today counted as done straight away, the streak and total one up
    /// when it wasn't already, so every surface flips at once.
    @discardableResult
    private func markClaimed(username: String, day: String) -> NLCheckinState? {
        guard let previous = current else { return nil }
        guard !previous.checkedInToday else { return previous }
        let claimed = NLCheckinState(
            checkedInToday: true,
            todayPoints: previous.todayPoints,
            days: (previous.days ?? []).contains(day) ? previous.days : (previous.days ?? []) + [day],
            total: previous.total.map { $0 + 1 },
            streak: previous.streak.map { $0 + 1 }
        )
        state = claimed
        return claimed
    }

    private func clear() {
        state = nil
        owner = nil
        stateDay = nil
        loadedAt = nil
    }

    /// Sleeps until the next Beijing midnight, then reads the new day.
    private func scheduleRollover() {
        rollover?.cancel()
        rollover = Task { [weak self] in
            while !Task.isCancelled {
                let wait = CheckinDay.nextStart().timeIntervalSinceNow + 1
                try? await Task.sleep(for: .seconds(max(wait, 1)))
                guard !Task.isCancelled, let self else { return }
                await self.refresh(force: true)
            }
        }
    }

    static func successToast(_ response: CheckinResponse, streak: Int?) -> String {
        let base = response.successMessage ?? AppString("签到成功")
        guard let streak, streak > 1 else { return base }
        return AppString("\(base)，已连续签到 \(streak) 天")
    }

    /// The server's own words when it gave a reason (a restricted account,
    /// a group without 签到), the friendly line otherwise.
    private static func reason(_ error: Error) -> String {
        (error as? DiscourseError)?.errorDescription ?? error.localizedDescription
    }

    // MARK: The device's memory

    private static func key(username: String) -> String {
        "nodeloc.checkin.\(username)"
    }

    static func remembered(username: String) -> Bool {
        UserDefaults.standard.string(forKey: key(username: username)) == CheckinDay.key()
    }

    private static func remember(username: String, day: String?) {
        UserDefaults.standard.set(day ?? CheckinDay.key(), forKey: key(username: username))
    }
}

private extension NLCheckinState {
    func with(checkedInToday: Bool) -> NLCheckinState {
        NLCheckinState(checkedInToday: checkedInToday, todayPoints: todayPoints, days: days, total: total, streak: streak)
    }
}
