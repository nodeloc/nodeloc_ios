//
//  AppAttestation.swift
//  nodeloc
//
//  Proves to the server that a check-in came from this app, signed by our
//  team, on a real device — the condition for the app check-in bonus.
//
//  The bearer token and the User-Agent prove nothing: both can be lifted into
//  a script. What cannot be lifted is an App Attest key: Apple generates it in
//  the Secure Enclave and certifies, through its own servers, that it belongs
//  to this App ID on genuine hardware. The key is registered once per account;
//  each check-in then signs a fresh server challenge with it (an assertion).
//
//  Every failure here degrades to a plain check-in. The protocol, shared with
//  Android, is docs/app-attestation.md in the Android repository.
//

import CryptoKit
import DeviceCheck
import Foundation
import UIKit

final class AppAttestation: CheckinAttestation, PostDeviceAttestation {
    static let shared = AppAttestation()

    private let defaults = UserDefaults.standard
    private var service: DCAppAttestService { .shared }

    /// Set on the first 404 from the challenge endpoint, for this launch. The
    /// endpoint is the server's switch: while it answers 404, check-ins go out
    /// bare, exactly as they did before.
    private var serverLacksIt = false

    func checkinProof(client: DiscourseClient) async -> [String: String]? {
        // The simulator, and devices without a Secure Enclave, cannot attest.
        guard !serverLacksIt, service.isSupported,
              let user = client.auth.username?.lowercased() else { return nil }
        let slot = Self.slot(for: user)
        if let until = defaults.object(forKey: slot + Self.refusedSuffix) as? Date, until > .now { return nil }
        do {
            let key = try await registeredKey(slot: slot, client: client)
            let challenge = try await challenge(Self.purposeCheckin, client: client)
            let assertion = try await service.generateAssertion(
                key.apple,
                clientDataHash: Self.digest(Self.message(Self.purposeCheckin, challenge))
            )
            return ["key_id": key.id, "challenge": challenge, "assertion": assertion.base64EncodedString()]
        } catch {
            if (error as? DiscourseError)?.statusCode == 404 { serverLacksIt = true }
            // The Secure Enclave no longer holds the key (a restore onto
            // another device, a reinstall): register a new one next time.
            if (error as? DCError)?.code == .invalidKey { forget(slot) }
            return nil
        }
    }

    /// The server no longer knows the key (revoked, or replaced by a newer
    /// device): drop it, and the next check-in registers a new one.
    func checkinVerdict(_ status: String?, client: DiscourseClient) {
        guard status == "key_unknown", let user = client.auth.username?.lowercased() else { return }
        forget(Self.slot(for: user))
    }

    // MARK: Post device (发帖设备)

    /// `client_device` for a post whose body is `raw`: this device's model,
    /// OS and app version, signed with the same registered key (registering
    /// one first if this account has none yet) over a fresh `post` challenge.
    /// The assertion's `clientDataHash` is the SHA-256 of `PostDevicePayload`.
    func clientDevice(raw: String, client: DiscourseClient) async -> [String: String]? {
        guard !serverLacksIt, service.isSupported,
              let user = client.auth.username?.lowercased(),
              let userID = client.auth.userID else { return nil }
        let slot = Self.slot(for: user)
        if let until = defaults.object(forKey: slot + Self.refusedSuffix) as? Date, until > .now { return nil }
        let device = DeviceInfo.current
        do {
            let key = try await registeredKey(slot: slot, client: client)
            let challenge = try await challenge(Self.purposePost, client: client)
            let payload = PostDevicePayload.text(
                platform: "ios",
                deviceModel: device.model,
                osVersion: device.os,
                appVersion: device.appVersion,
                userID: userID,
                bodySHA256: Self.hex(Data(SHA256.hash(data: Data(raw.utf8)))),
                challenge: challenge
            )
            let assertion = try await service.generateAssertion(key.apple, clientDataHash: Self.digest(payload))
            return [
                "platform": "ios",
                "app_version": device.appVersion,
                "device_model": device.model,
                "os_version": device.os,
                "key_id": key.id,
                "challenge": challenge,
                "attestation": assertion.base64EncodedString(),
            ]
        } catch {
            if (error as? DiscourseError)?.statusCode == 404 { serverLacksIt = true }
            if (error as? DCError)?.code == .invalidKey { forget(slot) }
            return nil
        }
    }

    // MARK: Registration

    private struct Key {
        /// What DeviceCheck calls the key: standard base64 of its SHA-256.
        let apple: String
        /// The same 32 bytes as the API spells every key id: base64url, unpadded.
        let id: String
    }

    /// The key registered for `slot`, registering one first when there is none.
    /// One key per account: an attestation is bound to the challenge it was
    /// made for, which belongs to one account.
    private func registeredKey(slot: String, client: DiscourseClient) async throws -> Key {
        if let apple = defaults.string(forKey: slot), let id = Self.urlSafe(apple) {
            return Key(apple: apple, id: id)
        }
        guard let hint = Self.deviceHint() else { throw DiscourseError.unsupported }
        let challenge = try await challenge(Self.purposeRegister, client: client)
        let apple = try await service.generateKey()
        guard let id = Self.urlSafe(apple) else { throw DiscourseError.unsupported }
        // A key that fails attestation is simply never used again; App Attest
        // has no way to delete one.
        let attestation = try await service.attestKey(
            apple,
            clientDataHash: Self.digest(Self.message(Self.purposeRegister, challenge, id, hint))
        )
        do {
            try await client.send("POST", "api/v1/app-attest/keys", json: [
                "platform": "ios",
                "key_id": id,
                "challenge": challenge,
                "attestation_object": attestation.base64EncodedString(),
                "device_hint": hint,
            ])
        } catch let error as DiscourseError {
            // A refused device is refused again tomorrow; asking every day would
            // only spend the server's per-account registration limit.
            if let code = error.serverCode, Self.deviceRefused.contains(code) {
                defaults.set(Date.now.addingTimeInterval(Self.refusedBackoff), forKey: slot + Self.refusedSuffix)
            }
            throw error
        }
        defaults.set(apple, forKey: slot)
        return Key(apple: apple, id: id)
    }

    private struct ChallengeAnswer: Decodable {
        let challenge: String
    }

    private func challenge(_ purpose: String, client: DiscourseClient) async throws -> String {
        let data = try await client.send("POST", "api/v1/app-attest/challenge", json: ["purpose": purpose])
        let answer = try NodelocJSON.decode(ChallengeAnswer.self, from: data)
        guard !answer.challenge.isEmpty else { throw DiscourseError.unsupported }
        return answer.challenge
    }

    private func forget(_ slot: String) {
        defaults.removeObject(forKey: slot)
    }

    // MARK: Protocol details (shared with Android; the server rebuilds them)

    static let purposeRegister = "register"
    static let purposeCheckin = "checkin"
    static let purposePost = "post"
    private static let refusedSuffix = ".refusedUntil"
    private static let deviceRefused: Set<String> = ["invalid_attestation", "attestation_untrusted"]
    private static let refusedBackoff: TimeInterval = 7 * 24 * 60 * 60

    /// What gets signed: `nodeloc-attest:v1:<purpose>:<challenge>[:<extra>…]`.
    /// App Attest signs a hash of it (`clientDataHash`), not the text.
    static func message(_ purpose: String, _ challenge: String, _ extra: String...) -> String {
        (["nodeloc-attest", "v1", purpose, challenge] + extra).joined(separator: ":")
    }

    static func digest(_ message: String) -> Data {
        Data(SHA256.hash(data: Data(message.utf8)))
    }

    static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    /// Standard base64 (DeviceCheck's key id) to unpadded base64url (the API's).
    static func urlSafe(_ base64: String) -> String? {
        guard let data = Data(base64Encoded: base64) else { return nil }
        return base64URL(data)
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Usernames stay out of UserDefaults' key list.
    private static func slot(for user: String) -> String {
        "nodeloc.attest." + base64URL(Data(SHA256.hash(data: Data(user.utf8)))).prefix(22)
    }

    /// `identifierForVendor`, hashed. It outlives a key lost to a restore, so
    /// the server can tie a fresh key back to a device it has seen. Nil while
    /// the device is still locked after a restart; the proof then waits for
    /// the next check-in rather than inventing an id that would merge devices.
    private static func deviceHint() -> String? {
        guard let id = UIDevice.current.identifierForVendor?.uuidString else { return nil }
        return base64URL(Data(SHA256.hash(data: Data(id.utf8))))
    }
}
