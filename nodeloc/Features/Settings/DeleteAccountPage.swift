//
//  DeleteAccountPage.swift
//  nodeloc
//
//  账号注销 — App Store guideline 5.1.1(v).
//

import SwiftUI

/// Asking for the account to be deleted:
/// `POST /api/v1/me/deletion {"password": …, "reason": …}`.
///
/// The backend confirms with the current password, or — for an account that
/// signed up through a social login and never set one — with the username.
/// Nothing is deleted then: the call files a request and signs the account
/// out everywhere. Signing in again within 30 days cancels it; an account
/// that stays away that long goes to the staff, and only their approval
/// deletes it (posts stay, signed by the anonymised account). Staff
/// (admin/moderator) are refused with a 403 and a message explaining why,
/// which is shown as-is.
struct DeleteAccountPage: View {
    let onClose: () -> Void

    @Environment(AppState.self) private var app
    @State private var isWorking = false
    @State private var isConfirmingDelete = false
    @State private var errorText: String?
    /// Whether the account has a password (`GET /api/v1/me/account` →
    /// `has_password`); nil until that answers.
    @State private var hasPassword: Bool?
    @State private var confirmation = ""
    /// Why, for whoever reviews the request. Optional.
    @State private var reason = ""

    /// The server's limit on the reason, in characters.
    private static let reasonLimit = 500

    var body: some View {
        VStack(spacing: 0) {
            SettingsBar(title: AppString("申请注销"), onClose: onClose)

            Form {
                Group {
                    warning
                    deleteSection

                    if let errorText {
                        Section {
                            Text(errorText)
                                .font(.footnote)
                                .foregroundStyle(Theme.danger)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .scrollIndicators(.hidden)
        }
        .background(Theme.bg.ignoresSafeArea())
        .disabled(isWorking)
        .task { hasPassword = await Self.accountHasPassword() }
        .alert(
            AppString("申请注销账号？"),
            isPresented: $isConfirmingDelete
        ) {
            Button("提交申请", role: .destructive) {
                Task { await requestDeletion() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("提交之后所有设备都会退出登录。30 天内重新登录，申请就会取消。")
        }
    }

    private var warning: some View {
        Section {
        VStack(alignment: .leading, spacing: 10) {
            Label("注销有 30 天冷静期", systemImage: "clock.badge.exclamationmark")
                .font(Theme.body(15, weight: .semibold))
                .foregroundStyle(Theme.danger)

            Text("提交申请之后，所有设备都会退出登录。30 天内只要重新登录，申请就自动取消。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text("满 30 天没有登录过，申请交给管理人员审核，通过之后账号才会注销：账号资料会被清空，关注和屏蔽关系、一对一私信会被删除，并退出群聊和频道。你发过的主题和回复会保留，署名变为已注销的账号。注销之后无法恢复。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
        }
    }

    private var deleteSection: some View {
        SettingsSection(
            title: AppString("注销"),
            footer: AppString("点击后需要再次确认。")
        ) {
            confirmationField

            // Optional, and read by whoever reviews the request.
            TextField(AppString("为什么要注销（选填，审核的人看得到）"), text: $reason, axis: .vertical)
                .lineLimit(2...5)
                .onChange(of: reason) { _, value in
                    if value.count > Self.reasonLimit { reason = String(value.prefix(Self.reasonLimit)) }
                }

            Button(role: .destructive) {
                isConfirmingDelete = true
            } label: {
                rowLabel(
                    hasPassword == nil ? AppString("检查中…") : AppString("申请注销"),
                    icon: "person.crop.circle.badge.clock",
                    isBusy: hasPassword == nil || isWorking
                )
            }
            .disabled(hasPassword == nil || !confirmationIsFilled)
        }
    }

    private var confirmationIsFilled: Bool {
        !confirmation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The current password, or the username for an account without one.
    @ViewBuilder
    private var confirmationField: some View {
        Group {
            if hasPassword == false {
                TextField(
                    AppString("输入你的用户名 \(DiscourseAuth.shared.username ?? "") 来确认"),
                    text: $confirmation
                )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            } else {
                SecureField(AppString("当前密码"), text: $confirmation)
                    .textContentType(.password)
            }
        }
    }

    private func rowLabel(_ title: String, icon: String, isBusy: Bool) -> some View {
        HStack(spacing: 12) {
            if isBusy {
                ProgressView().controlSize(.small)
                    .frame(width: 22)
            } else {
                Image(systemName: icon)
                    .frame(width: 22)
            }
            Text(title)
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    // MARK: Actions

    private struct AccountEnvelope: Decodable {
        struct Account: Decodable { var hasPassword: Bool? }
        var account: Account?
    }

    /// `GET /api/v1/me/account` → `has_password`. Unknown reads as "has one":
    /// the password is what almost every account confirms with, and a wrong
    /// guess only costs a 422 whose message says to enter the username.
    private static func accountHasPassword() async -> Bool {
        guard let data = try? await DiscourseClient().http.send("GET", "api/v1/me/account"),
              let envelope = try? NodelocJSON.decode(AccountEnvelope.self, from: data)
        else { return true }
        return envelope.account?.hasPassword ?? true
    }

    private func requestDeletion() async {
        // The server trims and case-folds the username; a password is sent verbatim.
        let secret = hasPassword == false
            ? confirmation.trimmingCharacters(in: .whitespacesAndNewlines)
            : confirmation
        isWorking = true
        errorText = nil
        defer { isWorking = false }
        do {
            try await DiscourseClient().deleteAccount(
                password: secret,
                reason: reason.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            ToastCenter.shared.show(AppString("注销申请已提交，30 天内重新登录就会取消"))
            // Same teardown the 退出登录 row performs: the request signed the
            // account out on every device, so anything still holding the
            // session would only 401.
            DiscourseLogin.shared.signOut()
            app.overlay = nil
            app.pageStack = []
            app.onboardingDone = false
            app.isGuest = false
            app.authed = false
        } catch {
            // Wrong password / username or too long a reason (422), staff
            // refused (403): the server's own message says which.
            errorText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }
}
