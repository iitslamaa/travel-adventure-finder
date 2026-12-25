//
//  RootTabView.swift
//  TravelScoreriOS
//
//  Created by Lama Yassine on 11/15/25.
//

import Combine
import SwiftUI
import MapKit

enum SocialRoute: Hashable {
    case profile(UUID)
    case friends(UUID)
    case friendRequests
    case friendMap(UUID)
    case country(Country)
}

@MainActor
final class SocialNavigationController: ObservableObject {
    @Published var path = NavigationPath()
    @Published var pendingProfileLoadUserId: UUID?
    private var profilePushStartedAt: [UUID: Date] = [:]

    var hasActiveRoute: Bool {
        !path.isEmpty
    }

    func push(_ route: SocialRoute) {
        SocialFeedDebug.log(
            "navigation.push.request route=\(debugDescription(for: route)) path_active=\(hasActiveRoute) " +
            "pending_profile=\(logField(pendingProfileLoadUserId?.uuidString))"
        )

        if case .profile(let userId) = route {
            profilePushStartedAt[userId] = Date()
            SocialFeedDebug.log("navigation.profile.push.start user=\(userId.uuidString) path_active=\(hasActiveRoute)")
            SocialFeedDebug.log("navigation.profile.loading.skip user=\(userId.uuidString) reason=push_direct")
            append(route)
            return
        }

        append(route)
    }

    private func append(_ route: SocialRoute) {
        let appendStartedAt = Date()
        SocialFeedDebug.log(
            "navigation.push.append.start route=\(debugDescription(for: route)) path_count_before=\(path.count) " +
            "path_active=\(hasActiveRoute)"
        )
        path.append(route)
        SocialFeedDebug.log(
            "navigation.push.appended route=\(debugDescription(for: route)) path_count_after=\(path.count) " +
            "path_active=\(hasActiveRoute) pending_profile=\(logField(pendingProfileLoadUserId?.uuidString)) " +
            "duration=\(SocialFeedDebug.duration(since: appendStartedAt)) \(profileRouteElapsed(for: route))"
        )
    }

    func reset() {
        SocialFeedDebug.log(
            "navigation.reset path_active=\(hasActiveRoute) pending_profile=\(logField(pendingProfileLoadUserId?.uuidString))"
        )
        pendingProfileLoadUserId = nil
        profilePushStartedAt.removeAll()
        path = NavigationPath()
    }

    func profileRouteDidAppear(userId: UUID) {
        SocialFeedDebug.log(
            "navigation.profile.appear user=\(userId.uuidString) pending_profile=\(logField(pendingProfileLoadUserId?.uuidString)) " +
            "elapsed=\(profileElapsed(for: userId))"
        )

        if pendingProfileLoadUserId == userId {
            pendingProfileLoadUserId = nil
            SocialFeedDebug.log("navigation.profile.loading.clear user=\(userId.uuidString)")
        } else if let pendingProfileLoadUserId {
            SocialFeedDebug.log(
                "navigation.profile.loading.keep appeared_user=\(userId.uuidString) pending_user=\(pendingProfileLoadUserId.uuidString)"
            )
        }
    }

    func showProfileLoadingScreen(for userId: UUID, reason: String) {
        let previous = pendingProfileLoadUserId
        pendingProfileLoadUserId = userId
        SocialFeedDebug.log(
            "navigation.profile.loading.show user=\(userId.uuidString) reason=\(reason) " +
            "previous=\(logField(previous?.uuidString))"
        )
    }

    private func debugDescription(for route: SocialRoute) -> String {
        switch route {
        case .profile(let userId):
            return "profile:\(userId.uuidString)"
        case .friends(let userId):
            return "friends:\(userId.uuidString)"
        case .friendRequests:
            return "friendRequests"
        case .friendMap(let userId):
            return "friendMap:\(userId.uuidString)"
        case .country(let country):
            return "country:\(country.iso2.uppercased())"
        }
    }

    private func profileRouteElapsed(for route: SocialRoute) -> String {
        guard case .profile(let userId) = route else { return "profile_elapsed=na" }
        return "profile_elapsed=\(profileElapsed(for: userId))"
    }

    private func profileElapsed(for userId: UUID) -> String {
        guard let startedAt = profilePushStartedAt[userId] else { return "not_started" }
        return SocialFeedDebug.duration(since: startedAt)
    }

    private func logField(_ value: String?) -> String {
        guard let value, !value.isEmpty else { return "nil" }
        return value
    }
}

private struct SocialProfileLoadingOverlay: View {
    let userId: UUID

    var body: some View {
        ProfileLoadingView()
            .transition(.opacity)
            .zIndex(10)
            .onAppear {
                SocialFeedDebug.log("navigation.profile.loading.overlay.appear user=\(userId.uuidString)")
            }
            .onDisappear {
                SocialFeedDebug.log("navigation.profile.loading.overlay.disappear user=\(userId.uuidString)")
            }
    }
}

private struct FloatingTabBarInsetPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct FloatingTabBarInsetEnvironmentKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var floatingTabBarInset: CGFloat {
        get { self[FloatingTabBarInsetEnvironmentKey.self] }
        set { self[FloatingTabBarInsetEnvironmentKey.self] = newValue }
    }
}

// Use the dock's real top edge, not an estimated height. NavigationStack
// and UIKit can already reserve some bottom space on different iOS releases.
private struct FloatingDockTopPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat? = nil

    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
        value = nextValue() ?? value
    }
}

private struct FloatingDockTopEnvironmentKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

extension EnvironmentValues {
    var floatingDockTop: CGFloat? {
        get { self[FloatingDockTopEnvironmentKey.self] }
        set { self[FloatingDockTopEnvironmentKey.self] = newValue }
    }
}

/// A page's actual visible bottom varies by route, device and keyboard.
/// Reserve only the part of that viewport obscured by the painted dock.
enum FloatingDockLayout {
    static func clearance(viewportBottom: CGFloat, dockTop: CGFloat?, gap: CGFloat = 8) -> CGFloat {
        guard let dockTop, dockTop.isFinite, viewportBottom.isFinite else { return 0 }
        return max(0, viewportBottom - dockTop + gap)
    }
}

private struct FloatingDockViewportModifier: ViewModifier {
    @Environment(\.floatingDockTop) private var dockTop
    let gap: CGFloat
    let alignment: Alignment

    @ViewBuilder
    func body(content: Content) -> some View {
        if let dockTop {
            GeometryReader { geometry in
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
                    .padding(.bottom, FloatingDockLayout.clearance(
                        viewportBottom: geometry.frame(in: .global).maxY,
                        dockTop: dockTop,
                        gap: gap
                    ))
            }
        } else {
            content
        }
    }
}

extension View {
    /// Apply once to a docked page's scroll viewport/paper panel, never to
    /// both the viewport and its contents. Sheets without the dock opt out.
    func floatingDockViewport(gap: CGFloat = 8, alignment: Alignment = .top) -> some View {
        modifier(FloatingDockViewportModifier(gap: gap, alignment: alignment))
    }
}

// Keep the observed profile model local to the route that needs it.
private struct OwnSocialProfileDestination: View {
    @EnvironmentObject private var profileVM: ProfileViewModel
    let userId: UUID

    var body: some View {
        ProfileView(userId: userId, showsBackButton: true, profileViewModel: profileVM)
    }
}

struct RootTabView: View {
    private enum Tab: Hashable {
        case discovery
        case planning
        case media
        case social
        case more
    }

    @EnvironmentObject private var sessionManager: SessionManager
    @EnvironmentObject private var currencyPreferenceStore: CurrencyPreferenceStore
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var socialNav = SocialNavigationController()
    @StateObject private var sharedTripInbox = SharedTripInboxStore()

    @State private var discoveryPath = NavigationPath()
    @State private var planningPath = NavigationPath()
    @State private var mediaPath = NavigationPath()
    @State private var morePath = NavigationPath()
    @State private var discoveryRootID = UUID()
    @State private var planningRootID = UUID()
    @State private var mediaRootID = UUID()
    @State private var socialRootID = UUID()
    @State private var moreRootID = UUID()

    @State private var selectedTab: Tab = .discovery
    @State private var floatingTabBarInset: CGFloat = 0
    @State private var floatingDockTop: CGFloat?

    var body: some View {
        TabView(selection: $selectedTab) {
        // Discovery
        NavigationStack(path: $discoveryPath) {
            DiscoveryView()
        }
        .id(discoveryRootID)
        .tag(Tab.discovery)

        // Planning
        NavigationStack(path: $planningPath) {
            PlanningView()
                .environmentObject(sharedTripInbox)
        }
        .id(planningRootID)
        .tag(Tab.planning)

        // Media
        NavigationStack(path: $mediaPath) {
            MediaView()
        }
        .id(mediaRootID)
        .tag(Tab.media)

        // Social (auth required)
        NavigationStack(path: $socialNav.path) {
            Group {
                if sessionManager.isAuthenticated,
                   let userId = sessionManager.userId {
                    SocialView(userId: userId)
                        .environmentObject(socialNav)
                } else {
                    guestLockedState(
                        backgroundImage: "travel3"
                    )
                }
            }
            .navigationDestination(for: SocialRoute.self) { route in
                socialDestination(route, navigator: socialNav)
            }
        }
        .overlay {
            if let pendingProfileLoadUserId = socialNav.pendingProfileLoadUserId {
                SocialProfileLoadingOverlay(userId: pendingProfileLoadUserId)
            }
        }
        .animation(.easeInOut(duration: 0.18), value: socialNav.pendingProfileLoadUserId)
        .id(socialRootID)
        .tag(Tab.social)

        // More
        NavigationStack(path: $morePath) {
            MoreView()
        }
        .id(moreRootID)
        .tag(Tab.more)
        }
        .ignoresSafeArea()
        .toolbar(.hidden, for: .tabBar)
        .overlay(alignment: .bottom) {
            GeometryReader { geo in
                customTabBar
                    .background {
                        GeometryReader { tabGeo in
                            Color.clear
                                .preference(
                                    key: FloatingTabBarInsetPreferenceKey.self,
                                    value: tabGeo.size.height + geo.safeAreaInsets.bottom + 6
                                )
                                .preference(key: FloatingDockTopPreferenceKey.self, value: tabGeo.frame(in: .global).minY)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, geo.safeAreaInsets.bottom + 6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
            .ignoresSafeArea()
        }
        .onPreferenceChange(FloatingTabBarInsetPreferenceKey.self) { inset in
            if floatingTabBarInset != inset { floatingTabBarInset = inset }
        }
        .environment(\.floatingTabBarInset, floatingTabBarInset)
        .onPreferenceChange(FloatingDockTopPreferenceKey.self) { top in
            if floatingDockTop != top { floatingDockTop = top }
        }
        .environment(\.floatingDockTop, floatingDockTop)
        .onChange(of: sessionManager.isAuthenticated) { _, isAuthenticated in
            guard !isAuthenticated else { return }
            resetNavigationState()
        }
        .onChange(of: sessionManager.userId) { _, userId in
            guard userId == nil else { return }
            resetNavigationState()
        }
        .onChange(of: scenePhase) { _, phase in
            Task {
                await sharedTripInbox.updateRealtimeConnection(isActive: phase == .active)

                guard phase == .active else { return }

                async let inboxRefresh: Void = sharedTripInbox.refresh()
                async let rateRefresh: Void = currencyPreferenceStore.refreshRatesIfNeeded()
                _ = await (inboxRefresh, rateRefresh)
            }
        }
        .task {
            await Task.yield()
            await sharedTripInbox.updateRealtimeConnection(isActive: scenePhase == .active)
            await sharedTripInbox.refresh()
        }
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbarColorScheme(.light, for: .navigationBar)
        .task(id: scenePhase) {
            if scenePhase == .active {
                await currencyPreferenceStore.refreshDailyWhileActive()
            }
        }
    }
    
    private func resetNavigationState() {
        selectedTab = .discovery
        discoveryPath = NavigationPath()
        planningPath = NavigationPath()
        mediaPath = NavigationPath()
        morePath = NavigationPath()
        socialNav.reset()
    }

    private func selectTab(_ tab: Tab) {
        // Button actions are serialized on the main actor. Avoid a second
        // state update and a run-loop lockout for each tab tap.
        if selectedTab == tab {
            resetPathIfNeeded(for: tab)
        } else {
            selectedTab = tab
        }
    }

    private func resetPathIfNeeded(for tab: Tab) {
        switch tab {
        case .discovery:
            guard !discoveryPath.isEmpty else { return }
            discoveryPath = NavigationPath()
        case .planning:
            guard !planningPath.isEmpty else { return }
            planningPath = NavigationPath()
        case .media:
            guard !mediaPath.isEmpty else { return }
            mediaPath = NavigationPath()
        case .social:
            guard socialNav.hasActiveRoute else { return }
            socialNav.reset()
        case .more:
            guard !morePath.isEmpty else { return }
            morePath = NavigationPath()
        }
    }

    private var customTabBar: some View {
        HStack(spacing: 4) {
            tabButton(.discovery, title: String(localized: "tab.discovery"), systemImage: "globe.americas.fill")
            tabButton(.planning, title: String(localized: "tab.planning"), systemImage: "list.bullet", badgeCount: sharedTripInbox.pendingCount)
            tabButton(.media, title: String(localized: "media.title"), systemImage: "newspaper.fill")
            tabButton(.social, title: String(localized: "social.title"), systemImage: "person.2.fill")
            tabButton(.more, title: String(localized: "tab.more"), systemImage: "ellipsis")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .background {
            ZStack {
                Image("country")
                    .resizable()
                    .scaledToFill()

                RoundedRectangle(cornerRadius: 30, style: .continuous)
                    .fill(Theme.ink.opacity(0.66))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 30, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .stroke(.white.opacity(0.18), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.18), radius: 14, y: 8)
    }

    private func guestLockedState(backgroundImage: String) -> some View {
        let bannerTitle = String(localized: "social.title")
        let cardTitle = String(localized: "guest.friends.card_title")
        let message = String(localized: "guest.friends.message")

        return ZStack {
            Theme.pageBackground(backgroundImage)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                Theme.titleBanner(bannerTitle)

                Spacer(minLength: 20)

                VStack(spacing: 24) {
                    Theme.featureCard(
                        icon: "person.2.fill",
                        title: cardTitle,
                        subtitle: message,
                        minHeight: 138
                    ) {
                        Image(systemName: "sparkles")
                            .foregroundColor(.black)
                    }

                    Button {
                        sessionManager.didContinueAsGuest = false
                        sessionManager.bumpAuthScreen()
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "paperplane.fill")
                                .font(.system(size: 16, weight: .bold))
                            Text("auth.create_account_log_in")
                                .font(.system(size: 18, weight: .bold))
                        }
                        .foregroundColor(Color(red: 0.19, green: 0.15, blue: 0.12))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 20)
                        .background(
                            RoundedRectangle(cornerRadius: 24, style: .continuous)
                                .fill(Color(red: 0.90, green: 0.84, blue: 0.72).opacity(0.96))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 24, style: .continuous)
                                .stroke(Color.white.opacity(0.55), lineWidth: 1)
                        )
                        .shadow(color: .black.opacity(0.14), radius: 10, y: 6)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, Theme.pageHorizontalInset)

                Spacer()
            }
        }
    }

    @ViewBuilder
    private func socialDestination(_ route: SocialRoute, navigator: SocialNavigationController) -> some View {
        let _ = SocialFeedDebug.log(
            "navigation.destination.build route=\(navigatorDebugDescription(for: route)) " +
            "pending_profile=\(navigator.pendingProfileLoadUserId?.uuidString ?? "nil")"
        )
        let _ = SocialFeedDebug.log(
            "navigation.destination.switch.start route=\(navigatorDebugDescription(for: route)) " +
            "session_user=\(sessionManager.userId?.uuidString ?? "nil") authenticated=\(sessionManager.isAuthenticated)"
        )

        switch route {
        case .profile(let userId):
            if sessionManager.userId == userId {
                let _ = SocialFeedDebug.log(
                    "navigation.destination.profile.own.construct user=\(userId.uuidString) injected_vm=true"
                )
                OwnSocialProfileDestination(userId: userId)
                    .environmentObject(navigator)
                    .onAppear {
                        SocialFeedDebug.log("navigation.destination.profile.own.appear user=\(userId.uuidString)")
                    }
                    .onDisappear {
                        SocialFeedDebug.log("navigation.destination.profile.own.disappear user=\(userId.uuidString)")
                    }
            } else {
                let _ = SocialFeedDebug.log(
                    "navigation.destination.profile.other.construct user=\(userId.uuidString) injected_vm=false"
                )
                ProfileView(userId: userId, showsBackButton: true)
                    .environmentObject(navigator)
                    .onAppear {
                        SocialFeedDebug.log("navigation.destination.profile.other.appear user=\(userId.uuidString)")
                    }
                    .onDisappear {
                        SocialFeedDebug.log("navigation.destination.profile.other.disappear user=\(userId.uuidString)")
                    }
            }
        case .friends(let userId):
            FriendsView(userId: userId, showsBackButton: true)
                .environmentObject(navigator)
                .onAppear {
                    SocialFeedDebug.log("navigation.destination.friends.appear user=\(userId.uuidString)")
                }
        case .friendMap(let userId):
            FriendMapView(userID: userId)
                .environmentObject(navigator)
        case .friendRequests:
            FriendRequestsView()
                .environmentObject(navigator)
                .onAppear {
                    SocialFeedDebug.log("navigation.destination.friend_requests.appear")
                }
        case .country(let country):
            CountryDetailView(country: country)
                .onAppear {
                    SocialFeedDebug.log(
                        "navigation.destination.country.appear iso2=\(country.iso2.uppercased()) id=\(country.id) name=\(country.name)"
                    )
                }
        }
    }

    private func navigatorDebugDescription(for route: SocialRoute) -> String {
        switch route {
        case .profile(let userId):
            return "profile:\(userId.uuidString)"
        case .friends(let userId):
            return "friends:\(userId.uuidString)"
        case .friendRequests:
            return "friendRequests"
        case .friendMap(let userId):
            return "friendMap:\(userId.uuidString)"
        case .country(let country):
            return "country:\(country.iso2.uppercased())"
        }
    }

    @ViewBuilder
    private func tabButton(_ tab: Tab, title: String, systemImage: String, badgeCount: Int = 0) -> some View {
        let isSelected = selectedTab == tab

        Button {
            selectTab(tab)
        } label: {
            VStack(spacing: 4) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: systemImage)
                        .font(TAFTypography.title(.bold))

                    if badgeCount > 0 {
                        Text(AppNumberFormatting.integerString(min(badgeCount, 9)))
                            .font(TAFTypography.caption(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 18, height: 18)
                            .background(Circle().fill(.red))
                            .offset(x: 10, y: -10)
                    }
                }
                Text(title)
                    .font(.caption.weight(isSelected ? .bold : .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
            }
            .foregroundStyle(.white.opacity(isSelected ? 1.0 : 0.91))
            .frame(maxWidth: .infinity)
            .frame(minHeight: 52)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(.white.opacity(0.16))
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityLabel(title)
        .accessibilityValue(badgeCount > 0 ? AppNumberFormatting.integerString(badgeCount) : "")
    }
}

struct MediaView: View {
    private enum LocalizedText {
        static func string(_ key: String, fallback: String) -> String {
            let localized = Bundle.main.localizedString(forKey: key, value: nil, table: nil)
            guard localized != key else {
                return fallback
            }
            return localized
        }
    }

    var body: some View {
        ZStack {
            Theme.pageBackground("travel5")
                .ignoresSafeArea()

            VStack(spacing: 0) {
                Theme.titleBanner(LocalizedText.string("media.title", fallback: "Media"))

                ScrollView {
                    VStack(spacing: 24) {
                        MediaSection(
                            title: LocalizedText.string(
                                "media.articles.title",
                                fallback: "Articles"
                            ),
                            subtitle: LocalizedText.string(
                                "media.articles.subtitle",
                                fallback: "Stories, guides, and inspiration for your next trip."
                            ),
                            cards: [
                                MediaCardContent(
                                    title: LocalizedText.string(
                                        "media.articles.featured.title",
                                        fallback: "Featured travel articles"
                                    ),
                                    subtitle: LocalizedText.string(
                                        "media.articles.featured.subtitle",
                                        fallback: "Hand-picked reads from the Travel AF team."
                                    ),
                                    icon: "newspaper.fill"
                                ),
                                MediaCardContent(
                                    title: LocalizedText.string(
                                        "media.articles.guides.title",
                                        fallback: "Destination guides"
                                    ),
                                    subtitle: LocalizedText.string(
                                        "media.articles.guides.subtitle",
                                        fallback: "Practical tips for choosing where to go next."
                                    ),
                                    icon: "map.fill"
                                )
                            ]
                        )

                        MediaSection(
                            title: LocalizedText.string(
                                "media.podcast.title",
                                fallback: "Podcast"
                            ),
                            subtitle: LocalizedText.string(
                                "media.podcast.subtitle",
                                fallback: "Listen to conversations about travel planning and discovery."
                            ),
                            cards: [
                                MediaCardContent(
                                    title: LocalizedText.string(
                                        "media.podcast.links.title",
                                        fallback: "Podcast links"
                                    ),
                                    subtitle: LocalizedText.string(
                                        "media.podcast.links.subtitle",
                                        fallback: "Find the latest episodes and listening options."
                                    ),
                                    icon: "mic.fill"
                                )
                            ]
                        )
                    }
                    .padding(.horizontal, Theme.pageHorizontalInset)
                    .padding(.top, 18)
                    .padding(.bottom, 16)
                }
                .floatingDockViewport()
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .navigationBar)
    }
}

private struct MediaSection: View {
    let title: String
    let subtitle: String
    let cards: [MediaCardContent]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(.black)
                    .fixedSize(horizontal: false, vertical: true)

                Text(subtitle)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.black.opacity(0.78))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 4)

            VStack(spacing: 14) {
                ForEach(cards) { card in
                    MediaCard(content: card)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MediaCardContent: Identifiable {
    let id = UUID()
    let title: String
    let subtitle: String
    let icon: String
}

private struct MediaCard: View {
    let content: MediaCardContent

    var body: some View {
        Theme.featureCard(
            icon: content.icon,
            title: content.title,
            subtitle: content.subtitle,
            minHeight: 118
        ) {
            Image(systemName: "plus")
                .foregroundStyle(Theme.textPrimary)
        }
    }
}

struct MoreView: View {
    var body: some View {
        ZStack {
            Theme.pageBackground("travel2")
                .ignoresSafeArea()

            VStack(spacing: 0) {
                Theme.titleBanner(String(localized: "more.title"))

                ScrollView {
                    VStack(spacing: 24) {
                        RemoteTerritoriesFeatureCard()

                        NavigationLink {
                            FeedbackView()
                        } label: {
                            MoreCard(
                                title: String(localized: "more.feedback.title"),
                                subtitle: String(localized: "more.feedback.subtitle"),
                                icon: "bubble.left.and.bubble.right"
                            )
                        }
                        .buttonStyle(.plain)

                        NavigationLink {
                            LegalView()
                        } label: {
                            MoreCard(
                                title: String(localized: "more.legal.title"),
                                subtitle: String(localized: "more.legal.subtitle"),
                                icon: "doc.text"
                            )
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, Theme.pageHorizontalInset)
                    .padding(.top, 18)
                    .padding(.bottom, 16)
                }
                .floatingDockViewport()
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .navigationBar)
    }
}

private struct MoreCard: View {
    let title: String
    let subtitle: String
    let icon: String

    var body: some View {
        Theme.featureCard(
            icon: icon,
            title: title,
            subtitle: subtitle
        ) {
            Image(systemName: "chevron.right")
                .foregroundStyle(Theme.textPrimary)
        }
    }
}

// MARK: - Remote geography collection

private struct RemoteTerritoriesFeatureCard: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            NavigationLink {
                RestrictedTerritoriesView()
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "globe.americas.fill")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                    Text("more.remote_territories.title")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(Theme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 6)
                    Image(systemName: "chevron.right")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("more.remoteTerritories")

            RemoteTerritoriesMiniMap()
                .frame(height: 158)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

            Text("more.remote_territories.summary")
                .font(.subheadline)
                .foregroundStyle(Theme.ink.opacity(0.8))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .background(Theme.listCardBackground())
    }
}

/// Reference locations, not claimed land areas. Larger island groups are
/// represented by several dots. Individual cards show a closer geographic view.
private struct RemoteTerritoriesMiniMap: View {
    private struct Location: Identifiable {
        let id: String
        let latitude: Double
        let longitude: Double
        var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
    }

    private let locations: [Location] = [
        .init(id: "BV", latitude: -54.42, longitude: 3.36),
        .init(id: "HM", latitude: -53.10, longitude: 73.52),
        .init(id: "IO", latitude: -6.15, longitude: 71.45),
        .init(id: "TF", latitude: -49.35, longitude: 69.20),
        .init(id: "TF-scattered", latitude: -22.35, longitude: 40.35),
        .init(id: "UM-midway", latitude: 28.21, longitude: -177.36),
        .init(id: "UM-palmyra", latitude: 5.88, longitude: -162.08),
        .init(id: "UM-navassa", latitude: 18.40, longitude: -75.01),
        .init(id: "UM-wake", latitude: 19.29, longitude: 166.62)
    ]

    var body: some View {
        Map(initialPosition: .rect(MKMapRect(
            x: MKMapRect.world.minX,
            y: MKMapRect.world.height * 0.38,
            width: MKMapRect.world.width,
            height: MKMapRect.world.height * 0.36
        )), interactionModes: []) {
            ForEach(locations) { location in
                Annotation("", coordinate: location.coordinate) {
                    Circle()
                        .fill(Theme.accent)
                        .frame(width: 9, height: 9)
                        .overlay(Circle().strokeBorder(.white, lineWidth: 1.4))
                }
            }
        }
        .mapStyle(.standard(elevation: .flat, pointsOfInterest: .excludingAll))
        .accessibilityLabel(Text("more.remote_territories.title"))
    }
}

private struct RestrictedTerritoriesView: View {
    @Environment(\.dismiss) private var dismiss

    private var countries: [Country] {
        CountryAPI.restrictedTerritories.sorted {
            $0.localizedDisplayName.localizedCaseInsensitiveCompare($1.localizedDisplayName) == .orderedAscending
        }
    }

    var body: some View {
        ZStack {
            Theme.pageBackground("travel2").ignoresSafeArea()
            VStack(spacing: 0) {
                Theme.titleBanner(String(localized: "more.remote_territories.title"))
                    .overlay(alignment: .topLeading) {
                        Button { dismiss() } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(Theme.ink)
                                .frame(width: 44, height: 44)
                                .background(Theme.chromeIconButtonBackground(size: 44))
                        }
                        .buttonStyle(.plain)
                        .padding(.leading, 16)
                        .padding(.top, 12)
                        .accessibilityLabel(Text("common.back"))
                    }
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("more.remote_territories.explanation")
                            .font(.subheadline)
                            .foregroundStyle(Theme.ink)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Theme.listCardBackground(corner: 20))

                        ForEach(countries) { country in
                            NavigationLink {
                                RestrictedTerritoryDetailView(country: country)
                            } label: {
                                HStack(spacing: 13) {
                                    Text(country.flagEmoji).font(.largeTitle)
                                    Text(country.localizedDisplayName)
                                        .font(.headline)
                                        .foregroundStyle(Theme.ink)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Spacer(minLength: 8)
                                    Image(systemName: "chevron.right")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Theme.ink.opacity(0.5))
                                }
                                .padding(14)
                                .frame(minHeight: 70)
                                .background(Theme.listCardBackground(corner: 20))
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("remoteTerritory.\(country.id)")
                        }
                    }
                    .padding(.horizontal, Theme.pageHorizontalInset)
                    .padding(.top, 12)
                    .padding(.bottom, 16)
                }
                .floatingDockViewport()
                .scrollIndicators(.hidden)
            }
        }
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
    }
}

/// Legacy profile and social links to these ISO codes land on this same page.
/// No personalized score, affordability, visa or seasonality claims here.
struct RestrictedTerritoryDetailView: View {
    let country: Country
    @EnvironmentObject private var bucketStore: BucketListStore
    @EnvironmentObject private var traveledStore: TraveledStore

    var body: some View {
        ZStack {
            Theme.pageBackground("travel5").ignoresSafeArea()
            ScrollView {
                VStack(spacing: 18) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 14) {
                            Text(country.flagEmoji).font(.largeTitle)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(country.localizedDisplayName)
                                    .font(.title2.weight(.bold))
                                    .fixedSize(horizontal: false, vertical: true)
                                if let region = country.localizedRegionLabel {
                                    Text(region).font(.subheadline).foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        // Earlier saved records stay in storage and may be removed here.
                        if bucketStore.ids.contains(country.id) || traveledStore.ids.contains(country.id) {
                            Text("more.remote_territories.saved_note")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if bucketStore.ids.contains(country.id) {
                                CountryMembershipButton(country: country, kind: .bucket, labeled: true)
                            }
                            if traveledStore.ids.contains(country.id) {
                                CountryMembershipButton(country: country, kind: .visited, labeled: true)
                            }
                        }
                    }
                    .padding(16)
                    .background(Theme.listCardBackground(corner: 22))

                    // Avoid drawing misleading coarse island outlines on the reference cards.
                    CountryOverviewCard(country: country, showsBoundary: country.id == "UM")
                }
                .padding(.horizontal, Theme.pageHorizontalInset)
                .padding(.vertical, 16)
            }
            .floatingDockViewport()
            .scrollIndicators(.hidden)
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
    }
}
