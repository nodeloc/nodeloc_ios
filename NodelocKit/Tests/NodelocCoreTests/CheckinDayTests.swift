import Foundation
import XCTest
@testable import NodelocCore

/// 签到 days are Beijing days (UTC+8), whatever the device's time zone, and
/// only "already checked in" is a quiet refusal.
final class CheckinDayTests: XCTestCase {
    private func date(_ iso: String) -> Date {
        ISO8601DateFormatter().date(from: iso)!
    }

    func testDayIsBeijingNotUTC() {
        // 23:30 UTC on the 6th is already 07:30 on the 7th in Beijing.
        XCTAssertEqual(CheckinDay.key(for: date("2026-12-06T23:30:00Z")), "2026-12-07")
        // 15:59 UTC is still 23:59 on the same Beijing day.
        XCTAssertEqual(CheckinDay.key(for: date("2026-12-06T15:59:00Z")), "2026-12-06")
        XCTAssertEqual(CheckinDay.key(for: date("2026-12-06T16:00:00Z")), "2026-12-07")
    }

    func testNextStartIsBeijingMidnight() {
        let next = CheckinDay.nextStart(after: date("2026-12-06T23:30:00Z"))
        XCTAssertEqual(next, date("2026-12-07T16:00:00Z"))
        XCTAssertEqual(CheckinDay.nextStart(after: date("2026-12-31T15:00:00Z")), date("2026-12-31T16:00:00Z"))
    }

    func testOnlyAlreadyCheckedInIsAQuietRefusal() {
        XCTAssertTrue(DiscourseClient.isAlreadyCheckedIn(.badResponse(409, message: "今天已经签到过了", code: "already_checked_in")))
        XCTAssertTrue(DiscourseClient.isAlreadyCheckedIn(.badResponse(400, message: nil, code: "already_checked_in")))
        XCTAssertTrue(DiscourseClient.isAlreadyCheckedIn(.badResponse(409)))
        // A restricted account or a group without 签到 is an error to show,
        // not a day to grey out.
        XCTAssertFalse(DiscourseClient.isAlreadyCheckedIn(.badResponse(403, message: "账号受限", code: "forbidden")))
        XCTAssertFalse(DiscourseClient.isAlreadyCheckedIn(.badResponse(500)))
    }

    func testBalanceRidesAlongOnTheShapedAnswer() throws {
        let response: CheckinResponse = try DiscourseClient.shaped([
            "success": true, "points": 10, "app_bonus": NSNull(), "user_date": "2026-12-07", "balance": 2995,
        ])
        XCTAssertEqual(response.balance, 2995)
        XCTAssertEqual(response.userDate, "2026-12-07")
    }
}
