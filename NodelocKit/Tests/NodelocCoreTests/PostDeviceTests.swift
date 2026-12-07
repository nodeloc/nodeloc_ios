import Foundation
import XCTest
@testable import NodelocCore
#if canImport(CryptoKit)
import CryptoKit
#endif

/// 发帖设备: the payload must match the server and Android byte for byte.
/// The vector is the one in the server's internal/attest/device_test.go and
/// mobile-api.md 发帖设备.
@MainActor
final class PostDeviceTests: XCTestCase {
    func testPayloadVector() throws {
        let body = "3fdaaf6cef77186b08c5e55f671add3e2b3915dda5b018e721f42f995b7d54ee"
        let text = PostDevicePayload.text(
            platform: "android", deviceModel: "Pixel 8", osVersion: "Android 15", appVersion: "2.3.0",
            userID: 42, bodySHA256: body, challenge: "Y2hhbGxlbmdl"
        )
        XCTAssertEqual(text, "nodeloc-post-device:v1\nandroid\nPixel 8\nAndroid 15\n2.3.0\n42\n\(body)\nY2hhbGxlbmdl")
        #if canImport(CryptoKit)
        let hex = { (data: Data) in data.map { String(format: "%02x", $0) }.joined() }
        XCTAssertEqual(hex(Data(SHA256.hash(data: Data("你好，nodeloc".utf8)))), body)
        XCTAssertEqual(hex(Data(SHA256.hash(data: Data(text.utf8)))), "fd40d93dcd20baa2ba3fc4a20fe7c5c9062101249cf70d88e2160c9d53ab2a95")
        #endif
    }

    func testPostedViaIsShapedAndDecoded() throws {
        let json = #"{"id":1,"post_number":2,"author":"alice","html":"<p>x</p>","posted_via":{"platform":"ios","device_model":"iPhone 16 Pro","os_version":"iOS 18.2","app_version":"2.3.0"}}"#
        let post = try NodelocJSON.decode(NLPost.self, from: Data(json.utf8))
        XCTAssertEqual(post.postedVia, PostedVia(platform: "ios", deviceModel: "iPhone 16 Pro", osVersion: "iOS 18.2", appVersion: "2.3.0"))
        let shaped = DiscourseShape.topicPost(post, canModerate: false)
        let topicPost = try NodelocJSON.decode(TopicPost.self, from: JSONSerialization.data(withJSONObject: shaped))
        XCTAssertEqual(topicPost.postedVia?.deviceModel, "iPhone 16 Pro")
        XCTAssertEqual(topicPost.postedVia?.osVersion, "iOS 18.2")
        let plain = try NodelocJSON.decode(NLPost.self, from: Data(#"{"id":1,"post_number":2,"author":"alice","html":""}"#.utf8))
        XCTAssertNil(plain.postedVia)
    }
}
