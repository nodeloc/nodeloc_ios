//
//  PostDevice.swift
//  nodeloc
//
//  发帖设备 (mobile-api.md on the server): a topic or reply sent from the app
//  may carry `client_device` — platform, model, OS and app version — signed
//  by the App Attest key already registered for the check-in bonus. The
//  server rebuilds the same payload, checks the assertion, and only then
//  shows the phone icon by the post's time, on the web and in the apps.
//
//  The payload is shared byte for byte with the server (internal/attest/
//  device.go) and Android (PostDevice.kt): eight lines joined by "\n", no
//  trailing newline, UTF-8. What gets signed is its SHA-256.
//

import Foundation

/// Supplies `client_device` for a post being sent. Set at launch by
/// `AppAttestation`, which lives outside the Kit (DeviceCheck is not
/// Foundation, and the Kit also builds on Linux).
protocol PostDeviceAttestation: AnyObject {
    /// The `client_device` object for a post whose body is `raw`, or nil to
    /// post without one. Never throws: a missing proof costs the icon, never
    /// the post.
    func clientDevice(raw: String, client: DiscourseClient) async -> [String: String]?
}

enum PostDevicePayload {
    static let prefix = "nodeloc-post-device:v1"

    /// The text whose SHA-256 is signed. `bodySHA256` is the lowercase hex
    /// SHA-256 of the `raw` sent, as its UTF-8 bytes.
    static func text(
        platform: String,
        deviceModel: String,
        osVersion: String,
        appVersion: String,
        userID: Int,
        bodySHA256: String,
        challenge: String
    ) -> String {
        [prefix, platform, deviceModel, osVersion, appVersion, String(userID), bodySHA256, challenge]
            .joined(separator: "\n")
    }
}
