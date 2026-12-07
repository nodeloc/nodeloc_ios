import Foundation
import XCTest
@testable import NodelocCore

/// The check-in answer with and without the app bonus (docs/app-attestation.md
/// in the Android repository), shaped the way `DiscourseClient.checkIn` does.
@MainActor
final class CheckinBonusTests: XCTestCase {
    private func shape(_ json: String) throws -> CheckinResponse {
        let result = try NodelocJSON.decode(NLCheckinResult.self, from: Data(json.utf8))
        return try DiscourseClient.shaped([
            "success": true, "points": result.points, "app_bonus": DiscourseShape.value(result.appBonus),
            "user_date": DiscourseShape.value(result.day),
        ])
    }

    func testBonusIsReadAndNamed() throws {
        let json = #"{"points":20,"balance":3015,"day":"2026-12-07","app_bonus":10,"attestation":{"status":"ok"}}"#
        let result = try NodelocJSON.decode(NLCheckinResult.self, from: Data(json.utf8))
        XCTAssertEqual(result.appBonus, 10)
        XCTAssertEqual(result.attestation?.status, "ok")

        let response = try shape(json)
        XCTAssertEqual(response.appBonus, 10)
        XCTAssertEqual(response.userDate, "2026-12-07")
        XCTAssertEqual(response.successMessage, "签到成功，获得 20 能量（含 App 加成 10）")
    }

    func testPlainCheckinKeepsTheOldToast() throws {
        let response = try shape(#"{"points":10,"balance":2995,"day":"2026-12-07"}"#)
        XCTAssertNil(response.appBonus)
        XCTAssertEqual(response.successMessage, "签到成功，获得 10 能量")
    }

    func testRefusalHasNoSuccessMessage() throws {
        let response: CheckinResponse = try DiscourseClient.shaped(["success": false, "message": "今天已经签到过了"])
        XCTAssertNil(response.successMessage)
    }
}
