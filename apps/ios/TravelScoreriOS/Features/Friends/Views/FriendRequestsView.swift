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
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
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
        VStack(spacing: 12) {
            searchBar
                .frame(width: contentWidth)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if isSearching {
                        searchResultsSection
                    } else if (vm.isLoading || !vm.hasAttemptedLoad)
                                && vm.incomingRequests.isEmpty && vm.outgoingRequests.isEmpty {
                        ProgressView(localizedString("friend_requests.loading", defaultValue: "Loading requests..."))
                            .frame(maxWidth: .infinity)
                            .padding(20)
                            .background(cardBackground(cornerRadius: 20))
                    } else if vm.incomingRequests.isEmpty && vm.outgoingRequests.isEmpty {
                        emptyStateCard(width: contentWidth)
                    } else {
                        if !vm.incomingRequests.isEmpty {
                            requestSection(
                                title: String(localized: "friend_requests.incoming.title"),
                                profiles: vm.incomingRequests,
                                row: incomingRequestRow
                            )
                        }
                        if !vm.outgoingRequests.isEmpty {
                            requestSection(
                                title: String(localized: "friend_requests.sent.title"),
                                profiles: vm.outgoingRequests,
                                row: { outgoingRequestRow(for: $0) }
                            )
                        }
                    }
                }
                .frame(width: contentWidth)
                .padding(.bottom, 16)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .padding(.top, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func requestSection<Row: View>(
        title: String,
        profiles: [Profile],
        @ViewBuilder row: @escaping (Profile) -> Row
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(Theme.ink)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                Text(AppNumberFormatting.integerString(profiles.count))
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Theme.ink.opacity(0.64))
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 8)

            ForEach(profiles) { profile in
                row(profile)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                if profile.id != profiles.last?.id {
                    Divider().padding(.leading, 72).padding(.trailing, 16)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground(cornerRadius: 20))
    }

    @ViewBuilder
    private var searchResultsSection: some View {
        if vm.isSearching {
            ProgressView(localizedString("friend_requests.search.loading", defaultValue: "Searching..."))
                .frame(maxWidth: .infinity, minHeight: 100)
                .background(cardBackground(cornerRadius: 20))
        } else if vm.searchResults.isEmpty {
            VStack(spacing: 6) {
                Text(localizedString("friend_requests.search.empty.title", defaultValue: "No people found"))
                    .font(.headline)
                    .foregroundStyle(Theme.ink)
                Text(localizedString("friend_requests.search.empty.subtitle", defaultValue: "Try another username."))
                    .font(.subheadline)
                    .foregroundStyle(Theme.ink.opacity(0.65))
                    .multilineTextAlignment(.center)
            }
            .padding(20)
            .frame(maxWidth: .infinity, minHeight: 100)
            .background(cardBackground(cornerRadius: 20))
        } else {
            VStack(spacing: 0) {
                ForEach(vm.searchResults) { profile in
                    searchResultRow(for: profile)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    if profile.id != vm.searchResults.last?.id {
                        Divider().padding(.leading, 72).padding(.trailing, 16)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .background(cardBackground(cornerRadius: 20))
        }
    }

    private func incomingRequestRow(for profile: Profile) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            profileHeader(for: profile)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    acceptButton(for: profile).fixedSize(horizontal: true, vertical: false)
                    declineButton(for: profile).fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: 8) {
                    acceptButton(for: profile)
                    declineButton(for: profile)
                }
            }
            .padding(.leading, dynamicTypeSize.isAccessibilitySize ? 0 : 56)
        }
        .disabled(pendingRequestIDs.contains(profile.id))
    }

    private func outgoingRequestRow(for profile: Profile, showStatus: Bool = false) -> some View {
        singleActionRow(for: profile, status: showStatus ? String(localized: "friend_requests.requested") : nil) {
            requestButton(title: String(localized: "friend_requests.cancel"), primary: false) {
                performRequest(for: profile.id) { try await vm.cancelRequest(to: profile.id) }
            }
        }
    }

    @ViewBuilder
    private func searchResultRow(for profile: Profile) -> some View {
        if vm.isIncomingRequest(profile.id) {
            incomingRequestRow(for: profile)
        } else if vm.isOutgoingRequest(profile.id) {
            outgoingRequestRow(for: profile, showStatus: true)
        } else {
            singleActionRow(for: profile) {
                requestButton(title: String(localized: "friend_requests.add"), primary: true) {
                    performRequest(for: profile.id) { try await vm.sendFriendRequest(to: profile.id) }
                }
            }
        }
    }

    private func singleActionRow<Action: View>(
        for profile: Profile,
        status: String? = nil,
        @ViewBuilder action: () -> Action
    ) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                profileHeader(for: profile, status: status)
                    .frame(minWidth: 120)
                action()
                    .fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 9) {
                profileHeader(for: profile, status: status)
                action()
                    .padding(.leading, dynamicTypeSize.isAccessibilitySize ? 0 : 56)
            }
        }
        .disabled(pendingRequestIDs.contains(profile.id))
    }

    private func acceptButton(for profile: Profile) -> some View {
        requestButton(title: String(localized: "friend_requests.accept"), primary: true) {
            performRequest(for: profile.id) { try await vm.acceptRequest(from: profile.id) }
        }
    }

    private func declineButton(for profile: Profile) -> some View {
        requestButton(title: String(localized: "friend_requests.decline"), primary: false) {
            performRequest(for: profile.id) { try await vm.rejectRequest(from: profile.id) }
        }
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

    private func profileHeader(for profile: Profile, status: String? = nil) -> some View {
        NavigationLink(value: SocialRoute.profile(profile.id)) {
            HStack(spacing: 12) {
                avatarView(for: profile)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(profile.fullName.isEmpty ? "@\(profile.username)" : profile.fullName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                        .fixedSize(horizontal: false, vertical: true)

                    if !profile.fullName.isEmpty {
                        Text("@\(profile.username)")
                            .font(.caption)
                            .foregroundStyle(Theme.ink.opacity(0.65))
                            .lineLimit(2)
                    }
                    if let status {
                        Text(status)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Theme.ink.opacity(0.65))
                    }
                }

                Spacer(minLength: 0)
                if pendingRequestIDs.contains(profile.id) {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
            .accessibilityLabel(Text("friends.search.placeholder"))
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
            .fill(Theme.controlPaper)
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(.white.opacity(0.55), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.07), radius: 6, y: 3)
    }

    private func localizedString(_ key: String, defaultValue: String) -> String {
        Bundle.main.localizedString(forKey: key, value: defaultValue, table: nil)
    }

    private func requestButton(
        title: String,
        primary: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(primary ? .white : Theme.ink)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .frame(minWidth: 76, minHeight: 44)
                .background(
                    primary ? Theme.ink : Theme.ink.opacity(0.06),
                    in: RoundedRectangle(cornerRadius: 11, style: .continuous)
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
        .frame(width: 44, height: 44)
        .clipShape(Circle())
    }
}
