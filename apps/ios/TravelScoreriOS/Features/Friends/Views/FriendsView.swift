import SwiftUI
import NukeUI
import Nuke

private enum FriendsScreenDebugLog {
    static func message(_ text: @autoclosure () -> String) {}
}

struct FriendsView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var socialNav: SocialNavigationController
    private let userId: UUID
    private let showsBackButton: Bool
    @StateObject private var friendsVM = FriendsViewModel()
    @FocusState private var isSearchFocused: Bool

    private var isOwnFriendsPage: Bool {
        SupabaseManager.shared.currentUserId == userId
    }

    private var displayedProfiles: [Profile] {
        let query = friendsVM.searchText.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !query.isEmpty else { return friendsVM.friends }

        let lowered = query.replacingOccurrences(of: "@", with: "").lowercased()
        return friendsVM.friends.filter { profile in
            profile.username.lowercased().contains(lowered) ||
            profile.fullName.lowercased().contains(lowered)
        }
    }

    init(userId: UUID, showsBackButton: Bool = false) {
        self.userId = userId
        self.showsBackButton = showsBackButton
    }

    private func socialHorizontalInset(for width: CGFloat) -> CGFloat {
        switch width {
        case ..<390:
            return 14
        case ..<430:
            return 14
        case ..<520:
            return 16
        default:
            return max((width - 680) / 2, 32)
        }
    }

    private func socialContentWidth(for width: CGFloat) -> CGFloat {
        max(width - (socialHorizontalInset(for: width) * 2), 0)
    }

    var body: some View {
        GeometryReader { geo in
            let horizontalInset = socialHorizontalInset(for: geo.size.width)
            let contentWidth = socialContentWidth(for: geo.size.width)

            ZStack {
                VStack(spacing: 0) {
                    Theme.titleBanner(String(localized: "friends.title"))

                    contentView(contentWidth: contentWidth)
                        .padding(.top, -4)
                        .frame(maxHeight: .infinity)
                        .floatingDockViewport()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                VStack {
                    HStack {
                        if showsBackButton {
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
                        }

                        Spacer()

                        if isOwnFriendsPage {
                            Button { socialNav.push(.friendRequests) } label: {
                                VStack(spacing: 3) {
                                    ZStack(alignment: .topTrailing) {
                                        ZStack {
                                            Theme.chromeIconButtonBackground(size: 44)
                                            Image(systemName: "person.badge.plus")
                                                .font(.system(size: 18, weight: .semibold))
                                                .foregroundStyle(.black)
                                        }
                                        if friendsVM.incomingRequestCount > 0 {
                                            Text(AppNumberFormatting.integerString(min(99, friendsVM.incomingRequestCount)))
                                                .font(.caption2.weight(.bold))
                                                .foregroundStyle(.white)
                                                .padding(4)
                                                .background(.red, in: Capsule())
                                                .offset(x: 5, y: -4)
                                        }
                                    }
                                    Text("social.requests.short")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(Theme.ink)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 3)
                                        .background(Theme.controlPaper, in: Capsule())
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text("social.requests.short"))
                            .accessibilityValue(AppNumberFormatting.integerString(friendsVM.incomingRequestCount))
                        }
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
            .alert(String(localized: "common.error"), isPresented: .constant(friendsVM.errorMessage != nil)) {
                Button(String(localized: "common.ok")) { friendsVM.errorMessage = nil }
            } message: {
                Text(friendsVM.errorMessage ?? "")
            }
            .pageRefresh(scope: userId.uuidString) {
                let shouldLoadRequestCount = isOwnFriendsPage
                let startedAt = Date()

                if shouldLoadRequestCount {
                    async let friendsLoad: Void = friendsVM.loadFriends(for: userId, forceRefresh: true)
                    async let requestCountLoad: Void = friendsVM.loadIncomingRequestCount()
                    _ = await (friendsLoad, requestCountLoad)
                } else {
                    await friendsVM.loadFriends(for: userId, forceRefresh: true)
                }

                FriendsScreenDebugLog.message(
                    "Initial task finished user=\(userId.uuidString) ownPage=\(isOwnFriendsPage) friends=\(friendsVM.friends.count) requestCount=\(friendsVM.incomingRequestCount) duration=\(Int(Date().timeIntervalSince(startedAt) * 1000))ms"
                )
            }
            .onReceive(NotificationCenter.default.publisher(for: .friendshipUpdated)) { _ in
                Task {
                    let startedAt = Date()
                    await friendsVM.loadFriends(for: userId, forceRefresh: true)

                    if isOwnFriendsPage {
                        await friendsVM.loadIncomingRequestCount()
                    }

                    FriendsScreenDebugLog.message(
                        "Friendship refresh finished user=\(userId.uuidString) ownPage=\(isOwnFriendsPage) friends=\(friendsVM.friends.count) requestCount=\(friendsVM.incomingRequestCount) duration=\(Int(Date().timeIntervalSince(startedAt) * 1000))ms"
                    )
                }
            }
    }

    private func contentView(contentWidth: CGFloat) -> some View {
        ScrollViewReader { proxy in
            ZStack {
                friendsNotebookBackground(corner: 22)
                    .allowsHitTesting(false)

                VStack(spacing: 12) {
                        searchBar
                            .padding(.horizontal, 16)
                            .padding(.top, 16)

                        ScrollView {
                            LazyVStack(spacing: 0) {
                                if !friendsVM.hasAttemptedLoad || (friendsVM.isLoading && friendsVM.friends.isEmpty) {
                                    ProgressView()
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 28)
                                        .accessibilityLabel(Text("common.loading"))
                                } else if displayedProfiles.isEmpty {
                                    emptyStateCard
                                } else {
                                    ForEach(displayedProfiles, id: \.id) { profile in
                                        Button {
                                            socialNav.push(.profile(profile.id))
                                        } label: {
                                            HStack(spacing: 14) {
                                                if let urlString = profile.avatarUrl,
                                                   let url = URL(string: urlString) {
                                                    LazyImage(url: url) { state in
                                                        if let image = state.image {
                                                            image
                                                                .resizable()
                                                                .scaledToFill()
                                                        } else {
                                                            Image(systemName: "person.crop.circle.fill")
                                                                .resizable()
                                                                .scaledToFill()
                                                                .foregroundColor(.gray)
                                                        }
                                                    }
                                                    .processors([
                                                        ImageProcessors.Resize(size: CGSize(width: 120, height: 120))
                                                    ])
                                                    .priority(.high)
                                                    .frame(width: 44, height: 44)
                                                    .clipShape(Circle())
                                                } else {
                                                    Image(systemName: "person.crop.circle.fill")
                                                        .resizable()
                                                        .scaledToFill()
                                                        .foregroundColor(.gray)
                                                        .frame(width: 44, height: 44)
                                                }

                                                VStack(alignment: .leading, spacing: 4) {
                                                    Text(profile.fullName.isEmpty ? "@\(profile.username)" : profile.fullName)
                                                        .font(.headline)
                                                        .foregroundStyle(.black)
                                                        .fixedSize(horizontal: false, vertical: true)
                                                    if !profile.fullName.isEmpty {
                                                        Text("@\(profile.username)")
                                                            .font(.subheadline)
                                                            .foregroundStyle(.black.opacity(0.68))
                                                            .lineLimit(2)
                                                    }
                                                }

                                                Spacer()

                                                Image(systemName: "chevron.right")
                                                    .font(.system(size: 14, weight: .semibold))
                                                    .foregroundColor(.black.opacity(0.35))
                                            }
                                            .padding(.horizontal, 14)
                                            .padding(.vertical, 9)
                                            .frame(maxWidth: .infinity, minHeight: 62, alignment: .leading)
                                            .contentShape(Rectangle())
                                            .background(Theme.controlPaper.opacity(0.87))
                                        }
                                        .buttonStyle(.plain)
                                        if profile.id != displayedProfiles.last?.id {
                                            Divider()
                                                .overlay(Theme.ink.opacity(0.06))
                                                .padding(.leading, 72)
                                        }
                                    }
                                }
                            }
                            .background(Theme.controlPaper.opacity(0.87))
                            .clipShape(RoundedRectangle(cornerRadius: 16))
                            .id("friendsListTop")
                            .padding(.horizontal, 16)
                            .padding(.top, 6)
                            .padding(.bottom, 16)
                        }
                        .scrollDismissesKeyboard(.interactively)
                        .frame(maxHeight: .infinity)
                }
            }
            .frame(width: contentWidth)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.top, 2)
        }
    }

    private var emptyStateCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "person.2")
                .font(.system(size: 44))
                .foregroundStyle(.black.opacity(0.7))

            Text(
                friendsVM.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? localizedString("friends.empty.title", defaultValue: "No friends yet")
                    : localizedString("friends.search.empty", defaultValue: "No friends match that search")
            )
            .font(TAFTypography.title(.bold))
            .foregroundStyle(.black)

            Text(
                friendsVM.errorMessage
                    ?? (
                        friendsVM.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? localizedString("friends.empty.subtitle", defaultValue: "When you add friends, they’ll show up here.")
                        : localizedString("friends.search.empty.subtitle", defaultValue: "Try a different name or username.")
                    )
            )
            .font(TAFTypography.section())
            .foregroundStyle(.black.opacity(0.72))
            .multilineTextAlignment(.center)

            if !friendsVM.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button(localizedString("common.clear", defaultValue: "Clear")) {
                    friendsVM.clearSearch()
                }
                .buttonStyle(.plain)
                .foregroundStyle(.black)
            } else if isOwnFriendsPage && friendsVM.errorMessage == nil {
                Button { socialNav.push(.friendRequests) } label: {
                    Label("friend_requests.search.title", systemImage: "person.badge.plus")
                        .frame(minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
            } else if friendsVM.errorMessage != nil {
                Button(localizedString("common.retry", defaultValue: "Retry")) {
                    Task {
                        await friendsVM.loadFriends(for: userId, forceRefresh: true)
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.black)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity)
    }

    private func friendsNotebookBackground(corner: CGFloat = 22) -> some View {
        GeometryReader { geo in
            ZStack {
                Image("friends-scroll")
                    .resizable(
                        capInsets: EdgeInsets(top: 140, leading: 90, bottom: 180, trailing: 90),
                        resizingMode: .stretch
                    )
                    .scaledToFill()
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()

                LinearGradient(
                    gradient: Gradient(colors: [Color.white.opacity(0.16), Color.clear]),
                    startPoint: .top,
                    endPoint: .center
                )
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .stroke(.white.opacity(0.18), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.12), radius: 10, y: 6)
    }

    private var searchBar: some View {
        HStack {
            Image(systemName: "magnifyingglass")
                .foregroundColor(.black)

            TextField(
                "",
                text: $friendsVM.searchText,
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
                .frame(height: 34)

            if !friendsVM.searchText.isEmpty {
                Button {
                    friendsVM.searchText = ""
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

    private func localizedString(_ key: String, defaultValue: String) -> String {
        Bundle.main.localizedString(forKey: key, value: defaultValue, table: nil)
    }
}
