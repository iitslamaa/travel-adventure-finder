//
//  FriendsSection.swift
//  TravelScoreriOS
//
//  Created by Lama Yassine on 2/13/26.
//

import Foundation
import SwiftUI
import NukeUI
import Nuke

struct FriendsSection: View {
    let relationshipState: RelationshipState
    let username: String
    let fullName: String
    let avatarURL: String?
    let friendCount: Int
    let onToggleFriend: () -> Void
    let onCancelRequest: () -> Void
    let onViewFriends: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var compactHeight: CGFloat = 204
    @State private var showUnfriendConfirmation = false

    private var hasSecondaryAction: Bool {
        relationshipState == .friends || relationshipState == .requestSent
    }

    private var detents: Set<PresentationDetent> {
        if dynamicTypeSize.isAccessibilitySize {
            return [.medium, .large]
        }
        return [.height(hasSecondaryAction ? compactHeight : compactHeight - 54), .large]
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                identityHeader
                    .padding(.bottom, 14)

                Button(action: onViewFriends) {
                    HStack(spacing: 12) {
                        rowIcon("person.2")
                        Text("friends.section.view_friends")
                            .font(.body.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Text(AppNumberFormatting.integerString(friendCount))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(Theme.ink.opacity(0.65))
                            .fixedSize()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.ink.opacity(0.48))
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight: 52)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)

                if hasSecondaryAction {
                    Divider()
                        .padding(.leading, 40)
                    if relationshipState == .friends {
                        Button(role: .destructive) {
                            showUnfriendConfirmation = true
                        } label: {
                            actionLabel("friends.section.unfriend", icon: "person.crop.circle.badge.minus")
                        }
                        .buttonStyle(.plain)
                    } else if relationshipState == .requestSent {
                        Button(role: .destructive, action: onCancelRequest) {
                            actionLabel("friends.section.cancel_request", icon: "xmark.circle")
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 24)
            .padding(.bottom, 12)
            .frame(maxWidth: 480)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .scrollBounceBehavior(.basedOnSize)
        .foregroundStyle(Theme.ink)
        // Let the system own the entire sheet surface (including the bottom
        // safe area). A clear presentation with a separate rounded card
        // produced a second, translucent drawer underneath on iOS 26.
        .presentationBackground(Theme.controlPaper)
        .presentationDetents(detents)
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(28)
        .alert(unfriendTitle, isPresented: $showUnfriendConfirmation) {
            Button("common.cancel", role: .cancel) {}
            Button("friends.section.unfriend", role: .destructive, action: onToggleFriend)
        } message: {
            Text("friends.action_sheet.subtitle")
        }
    }

    private var identityHeader: some View {
        HStack(spacing: 12) {
            avatar
                .frame(width: 44, height: 44)
                .clipShape(Circle())
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(displayName)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                if !handle.isEmpty && displayName != handle {
                    Text(handle)
                        .font(.subheadline)
                        .foregroundStyle(Theme.ink.opacity(0.65))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private var avatar: some View {
        if let avatarURL, let url = URL(string: avatarURL) {
            LazyImage(url: url) { state in
                if let image = state.image {
                    image.resizable().scaledToFill()
                } else {
                    avatarPlaceholder
                }
            }
            .processors([ImageProcessors.Resize(size: CGSize(width: 144, height: 144))])
        } else {
            avatarPlaceholder
        }
    }

    private var avatarPlaceholder: some View {
        Circle()
            .fill(Theme.ink.opacity(0.08))
            .overlay {
                Image(systemName: "person.fill")
                    .font(.title3)
                    .foregroundStyle(Theme.ink.opacity(0.55))
            }
    }

    private func rowIcon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.body.weight(.medium))
            .frame(width: 28)
            .accessibilityHidden(true)
    }

    private func actionLabel(_ title: LocalizedStringKey, icon: String) -> some View {
        HStack(spacing: 12) {
            rowIcon(icon)
            Text(title)
                .font(.body.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .foregroundStyle(Color(red: 0.66, green: 0.19, blue: 0.17))
        .frame(minHeight: 52)
        .contentShape(Rectangle())
    }

    private var handle: String {
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return trimmed.hasPrefix("@") ? trimmed : "@\(trimmed)"
    }

    private var displayName: String {
        let trimmed = fullName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return handle.isEmpty ? String(localized: "friends.section.title") : handle
    }

    private var unfriendTitle: String {
        guard !handle.isEmpty else { return String(localized: "friends.section.unfriend_confirm_title") }
        return String(format: String(localized: "friends.action_sheet.unfriend_user_format"), locale: Locale.current, handle)
    }
}
