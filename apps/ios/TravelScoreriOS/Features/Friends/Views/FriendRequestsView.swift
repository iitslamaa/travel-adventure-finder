//
//  FriendRequestsView.swift
//  TravelScoreriOS
//
//  Created by Lama Yassine on 2/10/26.
//

import SwiftUI
import NukeUI
import Nuke

private enum FriendRequestsScreenDebugLog {
    static func message(_ text: @autoclosure () -> String) {}
}

struct FriendRequestsView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var socialNav: SocialNavigationController
    @StateObject private var vm = FriendRequestsViewModel()
    @FocusState private var isSearchFocused: Bool
    @State private var pendingRequestIDs: Set<UUID> = []

    private func socialHorizontalInset(for width: CGFloat) -> CGFloat {
        switch width {
        case ..<390:
            return 16
        case ..<430:
            return 16
        case ..<520:
            return 18
        default:
            return max((width - 680) / 2, 32)
        }
    }

    private func socialContentWidth(for width: CGFloat) -> CGFloat {
        max(width - (socialHorizontalInset(for: width) * 2), 0)
    }

    private var isSearching: Bool {
        !vm.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        GeometryReader { geo in
            let horizontalInset = socialHorizontalInset(for: geo.size.width)
            let contentWidth = socialContentWidth(for: geo.size.width)

            ZStack {
                VStack(spacing: 0) {
                    Theme.titleBanner(localizedString("social.requests.short", defaultValue: "Requests"))

                    contentView(contentWidth: contentWidth)
                        .padding(.top, -4)
                        .frame(maxHeight: .infinity)
                        .floatingDockViewport()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                VStack {
                    HStack {
                        Button {
                            dismiss()
                        } label: {
                            ZStack {
                                Theme.chromeIconButtonBackground(size: 44)
                                Image(systemName: "chevron.left")
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundStyle(.black)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("common.back"))

                        Spacer()
                    }
                    .padding(.horizontal, horizontalInset)
                    .padding(.top, 12)

                    Spacer()
                }
            }
            .background(
                Theme.pageBackground("travel3")
                    .ignoresSafeArea()
            )
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .navigationBar)
        .pageRefresh {
            let startedAt = Date()
            await vm.loadData(forceRefresh: true)
            await vm.searchUsers()
            FriendRequestsScreenDebugLog.message(
                "Initial task finished incoming=\(vm.incomingRequests.count) outgoing=\(vm.outgoingRequests.count) duration=\(Int(Date().timeIntervalSince(startedAt) * 1000))ms"
            )
        }
        .onChange(of: vm.searchText) { _, _ in
            Task { await vm.searchUsers() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .friendshipUpdated)) { _ in
            Task {
                await vm.loadData(forceRefresh: true)
                await vm.searchUsers()
            }
        }
        .alert(String(localized: "common.error"), isPresented: .constant(vm.errorMessage != nil)) {
            Button(String(localized: "common.ok")) {
                vm.errorMessage = nil
            }
        } message: {
            Text(vm.errorMessage ?? "")
        }
    }

    private func contentView(contentWidth: CGFloat) -> some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 12) {
                    cardSectionTitle(localizedString("friend_requests.search.title", defaultValue: "Add Friends"))
                    searchBar
                    if isSearching {
                        searchResultsSection
                    }
                }
                .padding(16)
                .frame(width: contentWidth, alignment: .leading)
                .background(cardBackground(cornerRadius: 22))

                if !isSearching {
                    if vm.isLoading && vm.incomingRequests.isEmpty && vm.outgoingRequests.isEmpty {
                        ProgressView(localizedString("friend_requests.loading", defaultValue: "Loading requests..."))
                            .frame(maxWidth: .infinity)
                            .padding(20)
                            .background(cardBackground(cornerRadius: 22))
                    } else if vm.hasAttemptedLoad && vm.incomingRequests.isEmpty && vm.outgoingRequests.isEmpty {
                        emptyStateCard(width: contentWidth)
                    }

                    if !vm.incomingRequests.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            cardSectionTitle(localizedString("friend_requests.incoming.title", defaultValue: "Incoming Requests"))
                            ForEach(vm.incomingRequests) { profile in
                                incomingRequestRow(for: profile)
                                if profile.id != vm.incomingRequests.last?.id { Divider().opacity(0.4) }
                            }
                        }
                        .padding(16)
                        .frame(width: contentWidth, alignment: .leading)
                        .background(cardBackground(cornerRadius: 22))
                    }

                    if !vm.outgoingRequests.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            cardSectionTitle(localizedString("friend_requests.sent.title", defaultValue: "Sent Requests"))
                            ForEach(vm.outgoingRequests) { profile in
                                outgoingRequestRow(for: profile)
                                if profile.id != vm.outgoingRequests.last?.id { Divider().opacity(0.4) }
                            }
                        }
                        .padding(16)
                        .frame(width: contentWidth, alignment: .leading)
                        .background(cardBackground(cornerRadius: 22))
                    }
                }
            }
            .frame(width: contentWidth)
            .padding(.top, 12)
            .padding(.bottom, 16)
        }
        .scrollDismissesKeyboard(.interactively)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder
    private var searchResultsSection: some View {
        if isSearching {
            Group {
                if vm.isSearching {
                    ProgressView(localizedString("friend_requests.search.loading", defaultValue: "Searching..."))
                        .frame(maxWidth: .infinity, minHeight: 88, alignment: .center)
                } else if vm.searchResults.isEmpty {
                    VStack(spacing: 8) {
                        Text(localizedString("friend_requests.search.empty.title", defaultValue: "No people found"))
                            .font(TAFTypography.section(.bold))
                            .foregroundStyle(.black)

                        Text(localizedString("friend_requests.search.empty.subtitle", defaultValue: "Try another username."))
                            .font(TAFTypography.body())
                            .foregroundStyle(.black.opacity(0.7))
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, minHeight: 88, alignment: .center)
                } else {
                    VStack(spacing: 10) {
                        ForEach(vm.searchResults) { profile in
                            searchResultRow(for: profile)
                            if profile.id != vm.searchResults.last?.id { Divider().opacity(0.4) }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .top)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func incomingRequestRow(for profile: Profile) -> some View {
        VStack(spacing: 16) {
            profileHeader(for: profile)

            HStack(spacing: 12) {
                actionButton(
                    title: String(localized: "friend_requests.accept"),
                    foreground: .white,
                    background: Theme.accent.opacity(0.88),
                    border: .white.opacity(0.22)
                ) {
                    performRequest(for: profile.id) { try await vm.acceptRequest(from: profile.id) }
                }

                actionButton(
                    title: String(localized: "friend_requests.decline"),
                    foreground: .black.opacity(0.78),
                    background: Color(red: 0.95, green: 0.93, blue: 0.89).opacity(0.96),
                    border: .white.opacity(0.35)
                ) {
                    performRequest(for: profile.id) { try await vm.rejectRequest(from: profile.id) }
                }
            }
        }
        .padding(.vertical, 8)
        .disabled(pendingRequestIDs.contains(profile.id))
    }

    private func outgoingRequestRow(for profile: Profile) -> some View {
        VStack(spacing: 16) {
            profileHeader(for: profile)

            HStack(spacing: 12) {
                statusPill(title: localizedString("friend_requests.requested", defaultValue: "Requested"))

                actionButton(
                    title: localizedString("friend_requests.cancel", defaultValue: "Cancel"),
                    foreground: .black.opacity(0.78),
                    background: Color(red: 0.95, green: 0.93, blue: 0.89).opacity(0.96),
                    border: .white.opacity(0.35)
                ) {
                    performRequest(for: profile.id) { try await vm.cancelRequest(to: profile.id) }
                }
            }
        }
        .padding(.vertical, 8)
        .disabled(pendingRequestIDs.contains(profile.id))
    }

    private func searchResultRow(for profile: Profile) -> some View {
        VStack(spacing: 16) {
            profileHeader(for: profile)

            if vm.isIncomingRequest(profile.id) {
                HStack(spacing: 12) {
                    statusPill(title: localizedString("friend_requests.incoming.badge", defaultValue: "Incoming"))

                    actionButton(
                        title: String(localized: "friend_requests.accept"),
                        foreground: .white,
                        background: Theme.accent.opacity(0.88),
                        border: .white.opacity(0.22)
                    ) {
                        performRequest(for: profile.id) { try await vm.acceptRequest(from: profile.id) }
                    }
                }
            } else if vm.isOutgoingRequest(profile.id) {
                HStack(spacing: 12) {
                    statusPill(title: localizedString("friend_requests.requested", defaultValue: "Requested"))

                    actionButton(
                        title: localizedString("friend_requests.cancel", defaultValue: "Cancel"),
                        foreground: .black.opacity(0.78),
                        background: Color(red: 0.95, green: 0.93, blue: 0.89).opacity(0.96),
                        border: .white.opacity(0.35)
                    ) {
                        performRequest(for: profile.id) { try await vm.cancelRequest(to: profile.id) }
                    }
                }
            } else {
                actionButton(
                    title: localizedString("friend_requests.add", defaultValue: "Add"),
                    foreground: .white,
                    background: Theme.accent.opacity(0.88),
                    border: .white.opacity(0.22)
                ) {
                    performRequest(for: profile.id) { try await vm.sendFriendRequest(to: profile.id) }
                }
            }
        }
        .padding(.vertical, 8)
        .disabled(pendingRequestIDs.contains(profile.id))
    }

    private func performRequest(for id: UUID, action: @escaping @MainActor () async throws -> Void) {
        guard pendingRequestIDs.insert(id).inserted else { return }
        Task { @MainActor in
            defer { pendingRequestIDs.remove(id) }
            do {
                try await action()
                NotificationCenter.default.post(name: .friendshipUpdated, object: nil)
            } catch {
                vm.errorMessage = error.localizedDescription
            }
        }
    }

    private func profileHeader(for profile: Profile) -> some View {
        NavigationLink(value: SocialRoute.profile(profile.id)) {
            HStack(spacing: 14) {
                avatarView(for: profile)

                VStack(alignment: .leading, spacing: 4) {
                    Text(profile.fullName.isEmpty ? "@\(profile.username)" : profile.fullName)
                        .font(.headline)
                        .foregroundStyle(.black)
                        .fixedSize(horizontal: false, vertical: true)

                    Text("@\(profile.username)")
                        .font(.subheadline)
                        .foregroundStyle(.black.opacity(0.7))
                        .lineLimit(2)
                }

                Spacer(minLength: 0)
                if pendingRequestIDs.contains(profile.id) {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.black.opacity(0.4))
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func cardSectionTitle(_ title: String) -> some View {
        Text(title)
            .font(TAFTypography.section(.bold))
            .foregroundStyle(.black)
    }

    private func emptyStateCard(width: CGFloat) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "person.crop.circle.badge.plus")
                .font(.system(size: 32))
                .foregroundStyle(.black.opacity(0.7))

            Text(localizedString("friend_requests.empty.title", defaultValue: "No requests yet"))
                .font(.headline)
                .foregroundStyle(.black)

            Text(localizedString("friend_requests.empty.subtitle", defaultValue: "Search by username to add someone new, or manage requests here when they come in."))
                .font(.subheadline)
                .foregroundStyle(.black.opacity(0.75))
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 20)
        .frame(width: width)
        .background(cardBackground(cornerRadius: 20))
    }

    private func statusPill(title: String) -> some View {
        Text(title)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.black.opacity(0.72))
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                Capsule()
                    .fill(Color.white.opacity(0.55))
            )
            .overlay(
                Capsule()
                    .stroke(.white.opacity(0.36), lineWidth: 1)
            )
    }

    private var searchBar: some View {
        HStack {
            Image(systemName: "magnifyingglass")
                .foregroundColor(.black)

            TextField(
                "",
                text: $vm.searchText,
                prompt: Text("friends.search.placeholder")
                    .foregroundStyle(.black.opacity(0.55))
            )
            .textFieldStyle(.plain)
            .foregroundStyle(.black)
            .tint(.black)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .submitLabel(.search)
            .focused($isSearchFocused)
            .frame(maxWidth: .infinity)
            .frame(minHeight: 44)

            if !vm.searchText.isEmpty {
                Button {
                    vm.clearSearch()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Theme.ink)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("common.clear"))
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 48)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(Theme.controlPaper)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.black.opacity(0.05), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.08), radius: 4, y: 2)
    }

    private func cardBackground(cornerRadius: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(Color(red: 0.97, green: 0.95, blue: 0.90).opacity(0.94))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(.white.opacity(0.36), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.10), radius: 6, y: 4)
    }

    private func localizedString(_ key: String, defaultValue: String) -> String {
        Bundle.main.localizedString(forKey: key, value: defaultValue, table: nil)
    }

    private func actionButton(
        title: String,
        foreground: Color,
        background: Color,
        border: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(foreground)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 44)
                .padding(.horizontal, 8)
                .background(
                    Capsule()
                        .fill(background)
                )
                .overlay(
                    Capsule()
                        .stroke(border, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }

    private func avatarView(for profile: Profile) -> some View {
        Group {
            if let urlString = profile.avatarUrl,
               let url = URL(string: urlString) {
                LazyImage(url: url) { state in
                    if let image = state.image {
                        image
                            .resizable()
                            .scaledToFill()
                    } else if state.error != nil {
                        Image(systemName: "person.crop.circle.fill")
                            .resizable()
                            .scaledToFill()
                            .foregroundStyle(.gray)
                    } else {
                        ZStack {
                            Circle()
                                .fill(Color.gray.opacity(0.15))
                            ProgressView()
                                .scaleEffect(0.7)
                        }
                    }
                }
                .processors([
                    ImageProcessors.Resize(size: CGSize(width: 120, height: 120))
                ])
                .priority(.high)
            } else {
                Image(systemName: "person.crop.circle.fill")
                    .resizable()
                    .scaledToFill()
                    .foregroundStyle(.gray)
            }
        }
        .frame(width: 56, height: 56)
        .clipShape(Circle())
    }
}
