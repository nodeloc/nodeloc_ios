//
//  CapsuleControls.swift
//  nodeloc
//
//  The mini-program capsule — a ⋯ menu and an ✕ in one pill, pinned top
//  right, drawn by the app above whatever the mini app or game renders so it
//  can never be covered or imitated. Shared by the mini-app web view
//  (`AppWebViewOverlay`) and the game container (`GameContainerView`).
//

import SwiftUI

struct CapsuleControls<MenuContent: View>: View {
    var isLoading = false
    /// Space above the capsule. The containers ignore safe areas, so they
    /// pass the inset that keeps it clear of the status bar or notch.
    var topInset: CGFloat = UIApplication.topSafeAreaInset
    let onClose: () -> Void
    @ViewBuilder let menu: () -> MenuContent

    var body: some View {
        HStack(spacing: 2) {
            if isLoading {
                ProgressView()
                    .controlSize(.mini)
                    .tint(Theme.text)
                    .frame(width: 30, height: 30)
            }

            Menu {
                menu()
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(AppString("更多"))

            Divider()
                .frame(height: 16)
                .overlay(Theme.divider)

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(AppString("退出"))
        }
        .padding(.horizontal, 5)
        .frame(height: 34)
        .glassSurface(tint: Theme.bg.opacity(0.5))
        .shadow(color: .black.opacity(0.12), radius: 9, y: 4)
        .padding(.top, topInset)
    }
}
