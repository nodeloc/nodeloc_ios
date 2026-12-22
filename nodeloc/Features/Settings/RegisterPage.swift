//
//  RegisterPage.swift
//  nodeloc
//
//  App-iOS-Register: the one sign-up page, from the welcome screen's 注册 and
//  from the in-app login sheet's 免费注册 alike. It walks through the same
//  steps as the website's sign-up (Signup / Mobile-Signup):
//
//    邮箱 → 验证 → 资料 → 兴趣 → 欢迎
//
//  one at a time, with 上一步, a segment per step and "n / 4" above them.
//  Going back keeps what was typed. Nothing is registered until the last
//  step; the earlier ones only collect and check.
//
//  Follows the backend (mobile-api.md 注册, accounts.md):
//  - 邮箱: the address gets a 6-digit code (`POST auth/register/email-code`).
//    人机验证 comes from the server's config: sending the code takes a token
//    when `register_code` is on; registering then needs none for that email
//    within `register_pass_seconds` — otherwise it takes its own;
//  - 验证: the code is checked without being used up
//    (`POST auth/register/email-code/check`); registering still sends it,
//    which verifies the email and signs in when no approval is needed
//    (`logged_in`). A server without the check (404) just lets the step
//    pass, and a wrong code then comes back from registering — to this step;
//  - 资料: the username is checked as it's typed (`auth/username-check`),
//    with a few to try when it's taken; the nickname and the invite code are
//    optional (a wrong invite code fails the registration); 申请理由 appears
//    only when the server asks for it (registration review on, answered as a
//    `reason` field error) — there is no public flag; the password rule is
//    the server's: at least 10 characters;
//  - 兴趣: `GET /api/v1/interests` lists what can be picked — the site's
//    tags, hot and cold ones already mixed, in a new order on every load —
//    shown 12 at a time. What is picked sits in a row of its own above the
//    batch on offer, and registering carries the ids (`interests`). With
//    nothing to pick — a server from before interests — there are three
//    steps and no `interests` is sent;
//  - 欢迎: signed in by now. Up to three nodes to join, chosen from what was
//    picked (`GET /api/v1/me/interest-nodes`), 进入首页 and the way to
//    新人指引. The host is told about the sign-in when this screen is left.
//
//  A field the server refuses at the end goes back to the step that owns it.
//

import SwiftUI

struct RegisterPage: View {
    /// 已经有账号了？去登录.
    let onLogin: () -> Void
    /// Signed in (code verified, no review) and done with the welcome screen.
    let onSignedIn: () -> Void
    /// Registered but not signed in: under review, or the link route.
    let onPending: (String) -> Void
    /// The site's other ways in, and the passkey.
    var providers: [SocialAuthProvider] = []
    var onProvider: ((SocialAuthProvider) -> Void)?
    var onPasskey: (() -> Void)?

    @Environment(AppState.self) private var app

    /// In the order they are walked; the raw value is that order.
    private enum Step: Int {
        case email, code, profile, tags, done
    }

    @State private var step: Step = .email

    @State private var email = ""
    @State private var code = ""
    @State private var username = ""
    @State private var nickname = ""
    @State private var password = ""
    @State private var inviteCode = ""
    @State private var reason = ""
    @State private var agreed = false
    /// The server asked for 申请理由.
    @State private var needsReason = false

    @State private var usernameState: UsernameState = .idle
    @State private var usernameCheck: Task<Void, Never>?
    /// Names to try when the one typed is taken.
    @State private var usernameSuggestions: [String] = []
    /// Seconds until 重新发送; 0 when the button is live.
    @State private var resendIn = 0
    /// The address the last code went to.
    @State private var sentTo = ""
    /// "email:code" the server last said was right, so going back and forth
    /// doesn't ask again.
    @State private var checkedCode = ""
    /// The code was just sent again (said under the field).
    @State private var resent = false
    @State private var isSending = false
    @State private var isVerifying = false
    @State private var isSubmitting = false
    @State private var fieldErrors: [String: String] = [:]
    @State private var errorText: String?
    @State private var captchaGate = CaptchaGate()

    // 兴趣
    @State private var interests: [NLInterests.Interest] = []
    @State private var minPicks = 3
    @State private var maxPicks = 30
    /// Picked ids, in the order they were picked.
    @State private var picks: [Int] = []
    @State private var batch = 0
    /// Picks taken back since the last 换一批, newest first: they lead the batch on offer.
    @State private var returned: [Int] = []

    // 欢迎
    @State private var welcomeName = ""
    @State private var inviteUsed = false
    @State private var guideEnergy = 0
    @State private var suggestedNodes: [NLInterestNodes.Node] = []
    @State private var joinedNodes: Set<String> = []
    @State private var busyNodes: Set<String> = []
    @State private var nodeError: String?
    /// The host has been told about the sign-in.
    @State private var handedOver = false

    private enum UsernameState: Equatable {
        case idle, checking, available
        case unavailable(String)
    }

    private static let passwordMinimum = 10
    private static let batchSize = 12
    private static let topID = "register-top"

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 0).id(Self.topID)
                    if step != .done {
                        stepNav
                            .padding(.bottom, 20)
                        if let errorText {
                            errorBanner(errorText)
                                .padding(.bottom, 16)
                        }
                    }
                    stepBody
                }
                .padding(.horizontal, 24)
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: step) { _, _ in proxy.scrollTo(Self.topID, anchor: .top) }
        }
        .background(Theme.bg.ignoresSafeArea())
        .captchaGate(captchaGate)
        // Past the first step the system's back would throw the whole page
        // away; 上一步 above goes back one step instead.
        .navigationBarBackButtonHidden(step != .email)
        .onChange(of: username) { _, value in scheduleUsernameCheck(value) }
        .onChange(of: email) { _, _ in fieldErrors["email"] = nil }
        .onChange(of: code) { _, value in codeChanged(value) }
        .onChange(of: password) { _, _ in fieldErrors["password"] = nil }
        .task(id: resendIn) {
            guard resendIn > 0 else { return }
            try? await Task.sleep(for: .seconds(1))
            resendIn -= 1
        }
        .task(id: step) {
            // Asked again on the way to 资料 if the first try failed.
            if step == .email || step == .profile { await loadInterests() }
        }
        // Closed from the welcome screen without 进入首页: the account is
        // signed in all the same, so the host hears about it.
        .onDisappear { if step == .done { finish(openGuide: false) } }
    }

    @ViewBuilder
    private var stepBody: some View {
        switch step {
        case .email: emailStep
        case .code: codeStep
        case .profile: profileStep
        case .tags: tagsStep
        case .done: doneStep
        }
    }

    // MARK: Steps and progress

    /// 兴趣 only when there is something to pick.
    private var steps: [Step] {
        interests.isEmpty ? [.email, .code, .profile] : [.email, .code, .profile, .tags]
    }

    private var stepIndex: Int { steps.firstIndex(of: step) ?? 0 }

    private var stepNav: some View {
        HStack(spacing: 12) {
            if stepIndex > 0 {
                Button(action: goBack) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Theme.text)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .accessibilityLabel(AppString("上一步"))
            }
            HStack(spacing: 4) {
                ForEach(0..<steps.count, id: \.self) { index in
                    Capsule()
                        .fill(index <= stepIndex ? Theme.accent : Theme.neutral400)
                        .frame(height: 4)
                }
            }
            .accessibilityHidden(true)
            Text(verbatim: "\(stepIndex + 1) / \(steps.count)")
                .font(Theme.body(13))
                .monospacedDigit()
                .foregroundStyle(Theme.textMuted)
                .accessibilityLabel(AppString("第 \(stepIndex + 1) 步，共 \(steps.count) 步"))
        }
        .frame(minHeight: 32)
    }

    private func go(_ next: Step) {
        errorText = nil
        withAnimation(.easeInOut(duration: 0.2)) { step = next }
    }

    private func goBack() {
        guard stepIndex > 0 else { return }
        go(steps[stepIndex - 1])
    }

    private func stepHead(_ title: String, _ lead: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(Theme.heading(26, weight: .bold))
                .fixedSize(horizontal: false, vertical: true)
            Text(lead)
                .font(Theme.body(15))
                .foregroundStyle(Theme.textMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.bottom, 20)
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 15, weight: .semibold))
            Text(message)
                .font(Theme.body(14))
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(Theme.danger)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func primaryButton(_ title: String, busy: Bool, idle: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                HStack(spacing: 6) {
                    Text(title)
                    Image(systemName: "arrow.right").font(.system(size: 14, weight: .semibold))
                }
                .opacity(busy ? 0 : 1)
                if busy { ProgressView().tint(.white) }
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(AuthPrimaryPillStyle(disabled: idle))
        .disabled(busy || idle)
    }

    private func label(_ text: String) -> some View {
        Text(text).font(Theme.body(14, weight: .bold))
    }

    private func hint(_ text: String) -> some View {
        Text(text)
            .font(Theme.body(12))
            .foregroundStyle(Theme.textMuted)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func fieldError(_ key: String) -> some View {
        if let message = fieldErrors[key] { FieldErrorText(message: message) }
    }

    // MARK: 1 邮箱

    private var emailStep: some View {
        VStack(alignment: .leading, spacing: 0) {
            stepHead(AppString("创建你的 nodeloc 账号"), AppString("先填邮箱，我们发一个 6 位验证码给你。"))

            VStack(alignment: .leading, spacing: 8) {
                label(AppString("邮箱"))
                AuthInputField(
                    "name@example.com", text: $email,
                    keyboard: .emailAddress, contentType: .emailAddress,
                    submitLabel: .next, onSubmit: { sendCode(resend: false) },
                    leadingSymbol: "envelope"
                )
                fieldError("email")
            }

            agreement
                .padding(.top, 18)
            if let message = fieldErrors["agree"] {
                FieldErrorText(message: message)
                    .padding(.top, 6)
            }

            primaryButton(AppString("发送验证码"), busy: isSending) { sendCode(resend: false) }
                .padding(.top, 18)

            HStack(spacing: 4) {
                Text(AppString("已经有账号了？")).foregroundStyle(Theme.textMuted)
                Button(AppString("去登录"), action: onLogin)
                    .fontWeight(.bold)
                    .foregroundStyle(Theme.accent)
            }
            .font(Theme.body(15))
            .frame(maxWidth: .infinity)
            .padding(.top, 18)

            otherWays
        }
    }

    private var agreement: some View {
        HStack(alignment: .top, spacing: 10) {
            Button {
                agreed.toggle()
                fieldErrors["agree"] = nil
            } label: {
                Image(systemName: agreed ? "checkmark.square.fill" : "square")
                    .font(.system(size: 20))
                    .foregroundStyle(agreed ? Theme.accent : Theme.textMuted)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AppString("同意服务条款和隐私政策"))
            .accessibilityValue(agreed ? AppString("已选") : AppString("未选"))
            Text(AuthLegalCopy.registerAgreement)
                .font(Theme.body(14))
                .foregroundStyle(Theme.text.opacity(0.82))
                .tint(Theme.accent)
        }
    }

    @ViewBuilder
    private var otherWays: some View {
        // Apple has its own native button where the server takes it.
        let shown = providers.filter { $0.name != "apple" || !NodelocAuthCapabilities.appleNative }
        if !shown.isEmpty || onPasskey != nil {
            HStack(spacing: 12) {
                Rectangle().fill(Theme.divider).frame(height: 1)
                Text(AppString("或者用这些方式"))
                    .font(Theme.body(13))
                    .foregroundStyle(Theme.textMuted)
                    .fixedSize()
                Rectangle().fill(Theme.divider).frame(height: 1)
            }
            .padding(.vertical, 18)

            SocialIconRow(providers: shown, onProvider: onProvider, onPasskey: onPasskey)
        }
    }

    // MARK: 2 验证

    private var codeStep: some View {
        VStack(alignment: .leading, spacing: 0) {
            stepHead(AppString("查收验证码"), AppString("已发送到 \(sentTo)，10 分钟内有效。"))

            VStack(alignment: .leading, spacing: 8) {
                label(AppString("6 位验证码"))
                AuthInputField(
                    "······", text: $code,
                    keyboard: .numberPad, contentType: .oneTimeCode,
                    leadingSymbol: "checkmark.shield"
                )
                fieldError("email_code")
                if resent, fieldErrors["email_code"] == nil {
                    hint(AppString("验证码已重新发到 \(sentTo)"))
                }
            }

            primaryButton(AppString("验证"), busy: isVerifying, action: verifyCode)
                .padding(.top, 18)

            HStack {
                Button { sendCode(resend: true) } label: {
                    Group {
                        if isSending {
                            ProgressView()
                        } else if resendIn > 0 {
                            Text(AppString("\(resendIn) 秒后可以重新发送")).monospacedDigit()
                        } else {
                            Text(AppString("重新发送验证码"))
                        }
                    }
                    .foregroundStyle(canResend ? Theme.accent : Theme.textMuted)
                }
                .disabled(!canResend)
                Spacer(minLength: 12)
                Button(AppString("换个邮箱")) { go(.email) }
                    .foregroundStyle(Theme.accent)
            }
            .font(Theme.body(14, weight: .bold))
            .buttonStyle(.plain)
            .padding(.top, 18)

            Text(AppString("没收到？看看垃圾邮件箱，或者确认邮箱有没有写错。"))
                .font(Theme.body(13))
                .foregroundStyle(Theme.textMuted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.top, 20)
        }
    }

    // MARK: 3 资料

    private var profileStep: some View {
        VStack(alignment: .leading, spacing: 0) {
            stepHead(AppString("告诉大家怎么称呼你"), AppString("用户名是你的唯一标识，昵称可以随时改。"))

            preview
                .padding(.bottom, 18)

            VStack(alignment: .leading, spacing: 16) {
                usernameField
                nicknameField
                passwordField
                if needsReason { reasonField }
                inviteField
            }

            primaryButton(profileButtonTitle, busy: isSubmitting, idle: usernameState == .checking, action: profileNext)
                .padding(.top, 20)
        }
    }

    private var profileButtonTitle: String {
        if steps.contains(.tags) { return AppString("下一步") }
        return finishTitle
    }

    /// What the button that registers says.
    private var finishTitle: String {
        needsReason ? AppString("提交注册申请") : AppString("完成注册")
    }

    /// 别人看到的你: the nickname with the username after it, or just the
    /// username.
    private var preview: some View {
        let name = trimmedUsername
        let nick = trimmedNickname
        let shown: String
        if !nick.isEmpty {
            shown = nick
        } else if name.isEmpty {
            shown = AppString("你的名字")
        } else {
            shown = "u/" + name
        }
        let source = nick.isEmpty ? name : nick
        let initial = source.isEmpty ? AppString("你") : String(source.prefix(1)).uppercased()
        return HStack(spacing: 12) {
            Text(initial)
                .font(Theme.heading(18, weight: .bold))
                .foregroundStyle(Theme.onAccent)
                .frame(width: 44, height: 44)
                .background(Theme.accentFill, in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(AppString("别人看到的你"))
                    .font(Theme.body(12))
                    .foregroundStyle(Theme.textMuted)
                HStack(spacing: 6) {
                    Text(shown)
                        .font(Theme.body(16, weight: .bold))
                        .lineLimit(1)
                    if !nick.isEmpty, !name.isEmpty {
                        Text(verbatim: "u/" + name)
                            .font(Theme.body(14))
                            .foregroundStyle(Theme.textMuted)
                            .lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var usernameField: some View {
        VStack(alignment: .leading, spacing: 8) {
            label(AppString("用户名"))
            AuthInputField(
                AppString("3–20 位字母、数字或下划线"), text: $username,
                contentType: .username, leadingSymbol: "person"
            )
            usernameStatus
            fieldError("username")
            hint(AppString("3–20 位字母、数字、下划线、点或短横线，注册后不能改"))
            if !usernameSuggestions.isEmpty {
                FlowLayout(spacing: 8) {
                    Text(AppString("试试这些："))
                        .font(Theme.body(13))
                        .foregroundStyle(Theme.textMuted)
                        .padding(.vertical, 6)
                    ForEach(usernameSuggestions, id: \.self) { name in
                        Button { username = name } label: {
                            Text(verbatim: name)
                                .font(Theme.body(13, weight: .bold))
                                .foregroundStyle(Theme.text)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .overlay { Capsule().strokeBorder(Theme.divider, lineWidth: 1) }
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.pressable)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var usernameStatus: some View {
        switch usernameState {
        case .idle: EmptyView()
        case .checking:
            Text(AppString("正在检查…")).font(Theme.body(12)).foregroundStyle(Theme.textMuted)
        case .available:
            Label(AppString("可以使用"), systemImage: "checkmark.circle.fill")
                .font(Theme.body(12, weight: .semibold))
                .foregroundStyle(Theme.accent)
        case .unavailable(let message):
            FieldErrorText(message: message)
        }
    }

    private var nicknameField: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                label(AppString("昵称"))
                Text(AppString("选填"))
                    .font(Theme.body(12))
                    .foregroundStyle(Theme.textMuted)
            }
            AuthInputField("", text: $nickname, contentType: .nickname, leadingSymbol: "face.smiling")
            fieldError("name")
            hint(AppString("填了昵称，名字会显示成「昵称 + 用户名」；不填就只显示用户名。"))
        }
    }

    private var passwordField: some View {
        VStack(alignment: .leading, spacing: 8) {
            label(AppString("密码"))
            AuthInputField(
                AppString("至少 \(Self.passwordMinimum) 位"), text: $password,
                secure: true, contentType: .newPassword, leadingSymbol: "lock"
            )
            fieldError("password")
            if !password.isEmpty { passwordStrength }
        }
    }

    /// 太弱 / 一般 / 不错 / 很强, as the website scores it.
    private var passwordStrength: some View {
        let level = max(Self.passwordScore(password), 1)
        let names = [AppString("太弱"), AppString("一般"), AppString("不错"), AppString("很强")]
        let tint = level <= 1 ? Theme.danger : Theme.accent
        return HStack(spacing: 4) {
            ForEach(0..<4, id: \.self) { index in
                Capsule()
                    .fill(index < level ? tint : Theme.neutral400)
                    .frame(height: 4)
            }
            Text(names[level - 1])
                .font(Theme.body(12, weight: .semibold))
                .foregroundStyle(tint)
                .padding(.leading, 6)
                .fixedSize()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(AppString("密码强度：\(names[level - 1])"))
    }

    private var reasonField: some View {
        VStack(alignment: .leading, spacing: 8) {
            label(AppString("申请理由"))
            TextField(AppString("说说你怎么知道 nodeloc、想在这里做什么"), text: $reason, axis: .vertical)
                .lineLimit(3...6)
                .font(Theme.body(16))
                .padding(16)
                .background(Theme.neutral300.opacity(0.8), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            hint(AppString("现在注册需要管理员审核，通过后会邮件通知你。"))
            fieldError("reason")
        }
    }

    private var inviteField: some View {
        VStack(alignment: .leading, spacing: 8) {
            label(AppString("邀请码（选填）"))
            AuthInputField(
                AppString("有的话填上"), text: $inviteCode,
                leadingSymbol: "gift"
            )
            hint(AppString("填了邀请码，你和邀请人都能得到能量奖励。"))
            fieldError("invite_code")
        }
    }

    // MARK: 4 兴趣

    private var tagsStep: some View {
        VStack(alignment: .leading, spacing: 0) {
            stepHead(AppString("你对什么感兴趣？"), AppString("至少选 \(minPicks) 个，首页会先给你推这些内容。之后随时能改。"))

            HStack {
                Text(picks.isEmpty ? AppString("还没有选") : AppString("已选 \(picks.count) 个"))
                    .font(Theme.body(14, weight: .bold))
                    .foregroundStyle(picks.count >= minPicks ? Theme.accent : Theme.textMuted)
                Spacer(minLength: 12)
                if batchCount > 1 {
                    Button { withAnimation(.easeOut(duration: 0.15)) { nextBatch() } } label: {
                        Label(AppString("换一批"), systemImage: "arrow.clockwise")
                            .font(Theme.body(14, weight: .bold))
                            .foregroundStyle(Theme.text)
                            .padding(.horizontal, 14)
                            .frame(height: 36)
                            .background(Theme.chip, in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.pressable)
                }
            }
            .frame(minHeight: 36)
            .padding(.bottom, 12)

            // What is picked sits in a row of its own above what is on offer; a tap takes it back.
            if !chosenInterests.isEmpty {
                FlowLayout(spacing: 8) {
                    ForEach(chosenInterests) { interest in interestChip(interest) }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(AppString("已选 \(picks.count) 个"))

                Rectangle().fill(Theme.divider).frame(height: 1)
                    .padding(.vertical, 12)
            }

            FlowLayout(spacing: 8) {
                ForEach(offeredInterests) { interest in interestChip(interest) }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(AppString("兴趣标签"))

            if batchCount > 1 {
                hint(AppString("换一批不会丢掉已经选好的标签。"))
                    .padding(.top, 10)
            }

            primaryButton(tagsButtonTitle, busy: isSubmitting, idle: picks.count < minPicks) { submit(skipInterests: false) }
                .padding(.top, 20)

            Button(AppString("先跳过，以后再选")) { submit(skipInterests: true) }
                .font(Theme.body(14, weight: .bold))
                .foregroundStyle(Theme.textSecondary)
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity)
                .padding(.top, 16)
                .disabled(isSubmitting)
        }
    }

    private var tagsButtonTitle: String {
        if picks.count < minPicks { return AppString("再选 \(minPicks - picks.count) 个") }
        return AppString("\(finishTitle) · 已选 \(picks.count) 个")
    }

    private var batchCount: Int {
        max(1, (interests.count + Self.batchSize - 1) / Self.batchSize)
    }

    /// The picks, in the order they were made: 换一批 changes what's on offer,
    /// never what's picked.
    private var chosenInterests: [NLInterests.Interest] {
        picks.compactMap { id in interests.first { $0.id == id } }
    }

    /// What is on offer under the picks: picks just taken back first, then
    /// this batch, without anything picked. The server deals the list already
    /// mixed, so walking it batch by batch never repeats.
    private var offeredInterests: [NLInterests.Interest] {
        let start = (batch % batchCount) * Self.batchSize
        let current = Array(interests.dropFirst(start).prefix(Self.batchSize))
        let currentIDs = Set(current.map(\.id))
        let back = returned
            .filter { !currentIDs.contains($0) }
            .compactMap { id in interests.first { $0.id == id } }
        return (back + current).filter { !picks.contains($0.id) }
    }

    private func nextBatch() {
        batch += 1
        returned = []
    }

    private func interestChip(_ interest: NLInterests.Interest) -> some View {
        let on = picks.contains(interest.id)
        return Button { toggle(interest) } label: {
            HStack(spacing: 5) {
                if on {
                    Image(systemName: "checkmark").font(.system(size: 12, weight: .bold))
                }
                Text(interest.name).font(Theme.body(14, weight: .bold))
            }
            .foregroundStyle(on ? Theme.accent : Theme.text)
            .padding(.horizontal, 14)
            .frame(height: 38)
            .background(on ? Theme.accent.opacity(0.1) : Color.clear, in: Capsule())
            .overlay { Capsule().strokeBorder(on ? Theme.accent : Theme.neutral400, lineWidth: on ? 1.5 : 1) }
            .contentShape(Capsule())
        }
        .buttonStyle(.pressable)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func toggle(_ interest: NLInterests.Interest) {
        withAnimation(.easeOut(duration: 0.15)) {
            if let index = picks.firstIndex(of: interest.id) {
                picks.remove(at: index)
                returned.removeAll { $0 == interest.id }
                returned.insert(interest.id, at: 0)
            } else if picks.count < maxPicks {
                picks.append(interest.id)
                returned.removeAll { $0 == interest.id }
                // The batch on offer was picked clean: deal the next one.
                if offeredInterests.isEmpty, batchCount > 1 { nextBatch() }
            }
        }
    }

    // MARK: 欢迎

    private var doneStep: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(spacing: 10) {
                Image(systemName: "checkmark")
                    .font(.system(size: 30, weight: .bold))
                    .foregroundStyle(Theme.onAccent)
                    .frame(width: 72, height: 72)
                    .background(Theme.accentFill, in: Circle())
                    .padding(.top, 24)
                    .padding(.bottom, 6)
                    .accessibilityHidden(true)
                Text(AppString("欢迎你，\(welcomeName)"))
                    .font(Theme.heading(26, weight: .bold))
                    .multilineTextAlignment(.center)
                Text(welcomeLead)
                    .font(Theme.body(15))
                    .foregroundStyle(Theme.textMuted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
            .padding(.bottom, 22)

            if !suggestedNodes.isEmpty { nodeList.padding(.bottom, 4) }

            primaryButton(AppString("进入首页"), busy: false) { finish(openGuide: false) }
                .padding(.top, 14)

            Button(AppString("花两分钟走一遍新人指引")) { finish(openGuide: true) }
                .font(Theme.body(14, weight: .bold))
                .foregroundStyle(Theme.accent)
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity)
                .padding(.top, 16)
        }
    }

    private var welcomeLead: String {
        switch (guideEnergy > 0, inviteUsed) {
        case (true, true): return AppString("账号已经建好，走完新人指引能领 \(guideEnergy) 能量，邀请码也生效了。")
        case (true, false): return AppString("账号已经建好，走完新人指引能领 \(guideEnergy) 能量。")
        case (false, true): return AppString("账号已经建好，邀请码也生效了。")
        case (false, false): return AppString("账号已经建好。")
        }
    }

    private var nodeList: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(AppString("推荐你加入的节点"))
                .font(Theme.body(14, weight: .bold))
            ForEach(suggestedNodes) { node in nodeRow(node) }
            if let nodeError { FieldErrorText(message: nodeError) }
        }
    }

    private func nodeRow(_ node: NLInterestNodes.Node) -> some View {
        let joined = joinedNodes.contains(node.slug)
        let busy = busyNodes.contains(node.slug)
        return HStack(spacing: 12) {
            nodeFace(node)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "n/" + node.slug)
                    .font(Theme.body(15, weight: .bold))
                    .lineLimit(1)
                if let description = node.description, !description.isEmpty {
                    Text(description)
                        .font(Theme.body(13))
                        .foregroundStyle(Theme.textMuted)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            Button { toggleJoin(node) } label: {
                Text(joined ? AppString("已加入") : AppString("加入"))
                    .font(Theme.body(13, weight: .bold))
                    .foregroundStyle(joined ? Theme.text : Theme.bg)
                    .padding(.horizontal, 14)
                    .frame(height: 34)
                    .background(joined ? Theme.chip : Theme.text, in: Capsule())
                    .opacity(busy ? 0.5 : 1)
                    .contentShape(Capsule())
            }
            .buttonStyle(.pressable)
            .disabled(busy)
        }
        .padding(12)
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.divider, lineWidth: 1)
        }
    }

    private func nodeFace(_ node: NLInterestNodes.Node) -> some View {
        let tint = nodeAccentColor(node.color ?? "576F76")
        let letter = Text(String((node.name ?? node.slug).prefix(1)).uppercased())
            .font(Theme.body(15, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 40, height: 40)
            .background(tint, in: Circle())
        return Group {
            if let url = NodeSummaryFactory.resolvedURL(node.logoUrl) {
                CachedRemoteImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    letter
                }
            } else {
                letter
            }
        }
        .frame(width: 40, height: 40)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }

    // MARK: State

    private var trimmedEmail: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedUsername: String { username.trimmingCharacters(in: .whitespaces) }
    private var trimmedNickname: String { nickname.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedCode: String { code.trimmingCharacters(in: .whitespaces) }
    private var trimmedReason: String { reason.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var canResend: Bool { !isSending && resendIn == 0 }

    private static func matches(_ value: String, _ pattern: String) -> Bool {
        value.range(of: pattern, options: .regularExpression) != nil
    }

    private static func validEmail(_ value: String) -> Bool {
        matches(value, "^[^\\s@]+@[^\\s@]+\\.[^\\s@]+$")
    }

    /// The website's rule: 3–20 of letters, digits, `_`, `.` and `-`, with a
    /// letter or digit at both ends.
    private static func validUsername(_ value: String) -> Bool {
        matches(value, "^[A-Za-z0-9][A-Za-z0-9_.-]{1,18}[A-Za-z0-9]$")
    }

    private static func sixDigits(_ value: String) -> Bool {
        matches(value, "^[0-9]{6}$")
    }

    /// One point each: long enough, both cases, a digit, a symbol or 14+.
    private static func passwordScore(_ value: String) -> Int {
        var score = 0
        if value.count >= passwordMinimum { score += 1 }
        if value.contains(where: { $0.isASCII && $0.isUppercase }), value.contains(where: { $0.isASCII && $0.isLowercase }) { score += 1 }
        if value.contains(where: { $0.isASCII && $0.isNumber }) { score += 1 }
        if value.contains(where: { !($0.isASCII && ($0.isLetter || $0.isNumber)) }) || value.count >= 14 { score += 1 }
        return score
    }

    /// What the 邮箱 step needs; says what's missing under the fields.
    private func emailStepOK() -> Bool {
        var ok = true
        if !Self.validEmail(trimmedEmail) {
            fieldErrors["email"] = trimmedEmail.isEmpty ? AppString("填邮箱") : AppString("请填写有效的邮箱地址")
            ok = false
        }
        if !agreed {
            fieldErrors["agree"] = AppString("需要先同意条款才能继续")
            ok = false
        }
        return ok
    }

    /// What the 资料 step needs; says what's wrong under the fields.
    private func profileStepOK() -> Bool {
        var ok = true
        let name = trimmedUsername
        if name.isEmpty {
            fieldErrors["username"] = AppString("请先填一个用户名")
            ok = false
        } else if !Self.validUsername(name) {
            fieldErrors["username"] = name.count < 3
                ? AppString("至少 3 个字符")
                : AppString("只能用字母、数字、下划线、点或短横线，开头和结尾要是字母或数字")
            ok = false
        } else if case .unavailable = usernameState {
            ok = false
        }
        if password.isEmpty {
            fieldErrors["password"] = AppString("设个密码")
            ok = false
        } else if password.count < Self.passwordMinimum {
            fieldErrors["password"] = AppString("至少 \(Self.passwordMinimum) 位")
            ok = false
        } else if Self.passwordScore(password) < 2 {
            fieldErrors["password"] = AppString("有点简单，加点大小写或数字")
            ok = false
        }
        if needsReason, !(10...500).contains(trimmedReason.count) {
            fieldErrors["reason"] = AppString("用 10–500 个字说说你为什么想加入")
            ok = false
        }
        return ok
    }

    /// The step a refused field is on.
    private static func owner(of field: String) -> Step? {
        switch field {
        case "email", "agree": return .email
        case "email_code": return .code
        case "username", "name", "password", "invite_code", "reason": return .profile
        case "interests": return .tags
        default: return nil
        }
    }

    // MARK: Actions

    private func loadInterests() async {
        guard interests.isEmpty else { return }
        guard let found = try? await DiscourseClient().signupInterests(), !found.interests.isEmpty else { return }
        interests = found.interests
        minPicks = max(0, min(found.min ?? 3, found.interests.count))
        maxPicks = max(found.max ?? 30, minPicks)
    }

    private func sendCode(resend: Bool) {
        guard !isSending else { return }
        fieldErrors["email"] = nil
        fieldErrors["agree"] = nil
        fieldErrors["email_code"] = nil
        errorText = nil
        resent = false
        guard emailStepOK() else {
            if step != .email { go(.email) }
            return
        }
        let address = trimmedEmail
        // Just sent to this address and still counting down: on to the code,
        // not another mail.
        if !resend, sentTo == address, resendIn > 0 {
            go(.code)
            return
        }
        guard resend ? canResend : true else { return }
        isSending = true
        DiscourseError.lastErrorBody = nil
        Task {
            defer { isSending = false }
            do {
                let token = try await captchaGate.token(for: .registerCode)
                do {
                    try await DiscourseLogin.shared.requestSignupEmailCode(email: address, captcha: token)
                } catch AuthError.captchaRequired {
                    let fresh = try await captchaGate.token(for: .registerCode, force: true)
                    try await DiscourseLogin.shared.requestSignupEmailCode(email: address, captcha: fresh)
                }
                sentTo = address
                checkedCode = ""
                code = ""
                resendIn = 60
                resent = resend
                if step != .code { go(.code) }
            } catch is CancellationError {
            } catch {
                show(error, fallbackField: step == .code ? "email_code" : nil, failure: AppString("发送失败，请稍后重试"))
            }
        }
    }

    /// Typing the sixth digit verifies, like the website.
    private func codeChanged(_ value: String) {
        fieldErrors["email_code"] = nil
        if step == .code, Self.sixDigits(value.trimmingCharacters(in: .whitespaces)) { verifyCode() }
    }

    private func verifyCode() {
        guard !isVerifying else { return }
        let address = sentTo.isEmpty ? trimmedEmail : sentTo
        let digits = trimmedCode
        guard Self.sixDigits(digits) else {
            fieldErrors["email_code"] = AppString("请输入完整的 6 位验证码")
            return
        }
        let key = address + ":" + digits
        if checkedCode == key {
            go(.profile)
            return
        }
        isVerifying = true
        fieldErrors["email_code"] = nil
        resent = false
        DiscourseError.lastErrorBody = nil
        Task {
            defer { isVerifying = false }
            do {
                // False is a server without the check: registering does it.
                _ = try await DiscourseLogin.shared.checkSignupEmailCode(email: address, code: digits)
                checkedCode = key
                if step == .code { go(.profile) }
            } catch {
                fieldErrors["email_code"] = (error as? LocalizedError)?.errorDescription ?? AppString("验证码不对")
            }
        }
    }

    private func profileNext() {
        fieldErrors["password"] = nil
        fieldErrors["reason"] = nil
        fieldErrors["name"] = nil
        fieldErrors["invite_code"] = nil
        errorText = nil
        guard usernameState != .checking, profileStepOK() else { return }
        if steps.contains(.tags) {
            go(.tags)
        } else {
            submit(skipInterests: true)
        }
    }

    private func submit(skipInterests: Bool) {
        guard !isSubmitting else { return }
        fieldErrors = fieldErrors.filter { $0.key == "username" }
        errorText = nil
        // What the earlier steps collected, once more: it may have been
        // changed on the way back and forth.
        guard emailStepOK() else {
            go(.email)
            return
        }
        guard Self.sixDigits(trimmedCode) else {
            go(.code)
            fieldErrors["email_code"] = AppString("请输入完整的 6 位验证码")
            return
        }
        guard usernameState != .checking, profileStepOK() else {
            if step != .profile { go(.profile) }
            return
        }
        let picked = step == .tags && !skipInterests ? picks : []
        if step == .tags, !skipInterests, picked.count < minPicks { return }
        isSubmitting = true
        fieldErrors = [:]
        DiscourseError.lastErrorBody = nil
        Task {
            defer { isSubmitting = false }
            do {
                // The code's own check covers registration for 10 minutes;
                // a token only when the server says otherwise.
                let result: SignupResult
                do {
                    result = try await signup(captcha: nil, interests: picked)
                } catch AuthError.captchaRequired {
                    let token = try await captchaGate.token(for: .register, force: true)
                    result = try await signup(captcha: token, interests: picked)
                }
                switch result {
                case .signedIn: welcome(picked: picked)
                case .needsActivation(let message): onPending(DiscourseFormat.plainTextParagraphs(message))
                }
            } catch AuthError.signupNeedsActivation(let message) {
                onPending(DiscourseFormat.plainTextParagraphs(message))
            } catch is CancellationError {
            } catch {
                show(error, fallbackField: nil, failure: AppString("注册失败，请稍后重试"))
            }
        }
    }

    private func signup(captcha: String?, interests: [Int]) async throws -> SignupResult {
        try await DiscourseLogin.shared.signup(
            username: username,
            name: trimmedNickname,
            email: trimmedEmail,
            password: password,
            emailCode: trimmedCode,
            inviteCode: inviteCode,
            reason: needsReason ? reason : nil,
            captcha: captcha,
            interests: interests
        )
    }

    /// Field errors under their fields, on the step that owns the first of
    /// them; the rest above the step. A `reason` error is the server saying
    /// registration is under review.
    private func show(_ error: Error, fallbackField: String?, failure: String) {
        let fields = ServerFieldErrors.last()
        if fields["reason"] != nil, !needsReason {
            needsReason = true
        }
        var target: Step?
        for (key, message) in fields {
            guard let owner = Self.owner(of: key) else { continue }
            fieldErrors[key] = message
            if target == nil || owner.rawValue < (target?.rawValue ?? 0) { target = owner }
        }
        // A refused code has to be checked again.
        if fields["email_code"] != nil { checkedCode = "" }
        if let target {
            if target != step { go(target) }
            return
        }
        var message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        // A server failure: what failed, in words, and the status small at
        // the end for a report — never the raw "Internal server error".
        if let status = (error as? DiscourseError)?.statusCode, status >= 500 {
            message = failure + " (\(status))"
        }
        if let fallbackField { fieldErrors[fallbackField] = message } else { errorText = message }
    }

    private func scheduleUsernameCheck(_ value: String) {
        usernameCheck?.cancel()
        fieldErrors["username"] = nil
        usernameSuggestions = []
        let name = value.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { usernameState = .idle; return }
        guard Self.validUsername(name) else {
            usernameState = .unavailable(name.count < 3
                ? AppString("至少 3 个字符")
                : AppString("只能用字母、数字、下划线、点或短横线，开头和结尾要是字母或数字"))
            return
        }
        usernameState = .checking
        usernameCheck = Task {
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            do {
                let result = try await DiscourseClient().checkUsername(name)
                guard !Task.isCancelled else { return }
                if result.available == true {
                    usernameState = .available
                } else {
                    usernameState = .unavailable(ServerFieldErrors.last()["username"] ?? AppString("这个用户名已被占用"))
                    usernameSuggestions = Self.suggestions(for: name)
                }
            } catch {
                guard !Task.isCancelled else { return }
                // No answer at all (offline, timed out) says nothing about
                // the name: let it through, registering checks it anyway.
                guard (error as? DiscourseError)?.statusCode != nil else {
                    usernameState = .idle
                    return
                }
                let message = ServerFieldErrors.last()["username"]
                    ?? (error as? LocalizedError)?.errorDescription
                    ?? AppString("这个用户名不可用")
                usernameState = .unavailable(message)
            }
        }
    }

    /// A few names to try in place of a taken one, the website's three.
    private static func suggestions(for name: String) -> [String] {
        var stem = name
        while let last = stem.last, !(last.isASCII && (last.isLetter || last.isNumber)) { stem.removeLast() }
        guard !stem.isEmpty else { return [] }
        let year = String(Calendar(identifier: .gregorian).component(.year, from: Date()))
        var seen: [String] = []
        for candidate in [stem + "_dev", stem + year, "its_" + stem] {
            let cut = String(candidate.prefix(20))
            if validUsername(cut), !seen.contains(cut) { seen.append(cut) }
        }
        return seen
    }

    // MARK: 欢迎

    private func welcome(picked: [Int]) {
        usernameCheck?.cancel()
        welcomeName = trimmedNickname.isEmpty ? "u/" + trimmedUsername : trimmedNickname
        inviteUsed = !inviteCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        go(.done)
        Task {
            // Neither is worth an error: without them the screen is shorter.
            if let nodes = try? await DiscourseClient().interestNodes(limit: 3) { suggestedNodes = nodes }
        }
        Task {
            let guide: NLOnboarding? = try? await DiscourseClient().get("api/v1/me/onboarding")
            guideEnergy = guide?.energy ?? 0
        }
    }

    private func toggleJoin(_ node: NLInterestNodes.Node) {
        let slug = node.slug
        guard !busyNodes.contains(slug) else { return }
        let leaving = joinedNodes.contains(slug)
        busyNodes.insert(slug)
        nodeError = nil
        Task {
            defer { busyNodes.remove(slug) }
            do {
                if leaving {
                    try await DiscourseClient().leaveNode(slug: slug)
                    joinedNodes.remove(slug)
                } else {
                    try await DiscourseClient().joinNode(slug: slug)
                    joinedNodes.insert(slug)
                }
            } catch {
                nodeError = (error as? LocalizedError)?.errorDescription ?? AppString("操作失败，请稍后重试")
            }
        }
    }

    /// Hands the sign-in to the host — once — and, for the link under 进入首页,
    /// opens 新人指引 once the host has put the app up.
    private func finish(openGuide: Bool) {
        guard !handedOver else { return }
        handedOver = true
        onSignedIn()
        guard openGuide else { return }
        let state = app
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(700))
            state.pushPage(.onboardingGuide)
        }
    }
}

extension SocialAuthProvider {
    /// The bare brand name, for the row of chips under 注册.
    var shortTitle: String {
        switch name {
        case "google_oauth2", "google": return "Google"
        case "github": return "GitHub"
        case "twitter": return "X"
        case "telegram": return "Telegram"
        case "discord": return "Discord"
        case "linkedin": return "LinkedIn"
        default: return name.capitalized
        }
    }
}

/// The third-party sign-in buttons, icon only, one centred row — the same on
/// the login and sign-up pages. Each calls the community's own sign-in for
/// that provider; the name is the accessibility label.
struct SocialIconRow: View {
    let providers: [SocialAuthProvider]
    var onProvider: ((SocialAuthProvider) -> Void)?
    var onPasskey: (() -> Void)?

    var body: some View {
        HStack(spacing: 16) {
            ForEach(providers) { provider in
                Button { onProvider?(provider) } label: {
                    Group {
                        if let asset = provider.assetName {
                            Image(asset).resizable().scaledToFit().frame(width: 22, height: 22)
                        } else {
                            // A provider we ship no mark for still gets a button.
                            Image(systemName: provider.fallbackSymbol).font(.system(size: 19, weight: .medium))
                        }
                    }
                    .foregroundStyle(Theme.text)
                    .frame(width: AuthMetrics.controlHeight, height: AuthMetrics.controlHeight)
                    .background(Theme.neutral300.opacity(0.35), in: Circle())
                    .overlay(Circle().strokeBorder(Theme.divider, lineWidth: 1))
                    .contentShape(Circle())
                }
                .buttonStyle(.pressable)
                .accessibilityLabel(provider.title)
            }
            if let onPasskey {
                Button(action: onPasskey) {
                    Image(systemName: "person.badge.key")
                        .font(.system(size: 19, weight: .medium))
                        .foregroundStyle(Theme.text)
                        .frame(width: AuthMetrics.controlHeight, height: AuthMetrics.controlHeight)
                        .background(Theme.neutral300.opacity(0.35), in: Circle())
                        .overlay(Circle().strokeBorder(Theme.divider, lineWidth: 1))
                        .contentShape(Circle())
                }
                .buttonStyle(.pressable)
                .accessibilityLabel(AppString("用通行密钥登录"))
            }
        }
        .frame(maxWidth: .infinity)
    }
}
