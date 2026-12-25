import SwiftUI
import NukeUI
import Nuke

struct ProfileHeaderView: View {
    let profile: Profile?
    let username: String
    let homeCountryCodes: [String]
    let visitedCountryCodes: [String]
    let relationshipState: RelationshipState?
    let isFriendActionPending: Bool
    let onToggleFriend: () -> Void
    let onOpenCountry: (String) -> Void
    @State private var showHomeFlagsSheet = false
    @State private var selectedBadge: ProfileBadge?
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var effectiveState: RelationshipState {
        relationshipState ?? .none
    }

    private var isCompactLayout: Bool {
        horizontalSizeClass == .compact
    }

    private var headerSpacing: CGFloat {
        isCompactLayout ? 10 : 22
    }

    private var identityColumnWidth: CGFloat {
        isCompactLayout ? 116 : 150
    }

    private var visibleHomeCountryCodes: [String] {
        Array(homeCountryCodes.prefix(homeCountryCodes.count > 3 ? 2 : 3))
    }

    private var showsHomeFlagsOverflow: Bool {
        homeCountryCodes.count > visibleHomeCountryCodes.count
    }

    private var earnedBadges: [ProfileBadge] {
        ProfileBadgeCatalog.badges(for: visitedCountryCodes)
    }

    private var hasGoldBadgeState: Bool {
        visitedCountryCodes.count >= 100
    }

    private var goldBadgeTint: Color {
        Color(red: 0.84, green: 0.67, blue: 0.20)
    }

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .center, spacing: 16)) : AnyLayout(HStackLayout(alignment: .top, spacing: headerSpacing))
        return layout {
            identitySection
                .frame(width: dynamicTypeSize.isAccessibilitySize ? nil : identityColumnWidth)

            ProfileBadgeShowcaseView(
                badges: earnedBadges,
                visitedCountryCount: visitedCountryCodes.count,
                onSelectBadge: presentBadgeToast
            )
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.top, isCompactLayout ? 8 : 6)
            .layoutPriority(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, isCompactLayout ? 14 : 20)
        .padding(.top, isCompactLayout ? 18 : 20)
        .padding(.bottom, isCompactLayout ? 16 : 18)
        .background(headerBackground)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(color: .black.opacity(0.12), radius: 8, y: 4)
        .overlay(alignment: .bottomTrailing) {
            if let selectedBadge {
                badgeToast(selectedBadge)
                    .padding(.trailing, 14)
                    .padding(.bottom, 12)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: selectedBadge?.id)
        .sheet(isPresented: $showHomeFlagsSheet) {
            CountryCodesSheet(title: String(localized: "profile.header.home_flags"), countryCodes: homeCountryCodes, onOpenCountry: onOpenCountry)
        }
    }

    private var identitySection: some View {
        VStack(alignment: .center, spacing: 12) {
            avatarView
                .frame(width: 104, height: 104)

            VStack(alignment: .center, spacing: 6) {
                Text(profile?.formattedFullName ?? "")
                    .font(.title2)
                    .fontWeight(.semibold)
                    .foregroundColor(.black)
                    .lineLimit(2)
                    .minimumScaleFactor(0.72)
                    .multilineTextAlignment(.center)

                if !username.isEmpty {
                    Text("@\(username)")
                        .font(.caption)
                        .foregroundStyle(.black.opacity(0.72))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                    if effectiveState != .selfProfile {
                        ctaButton
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                }

                if !homeCountryCodes.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(visibleHomeCountryCodes, id: \.self) { code in
                            Button {
                                onOpenCountry(code)
                            } label: {
                                Text(flagEmoji(for: code))
                                    .font(.title3)
                                    .frame(minWidth: 28, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(countryName(for: code))
                        }

                        if showsHomeFlagsOverflow {
                            Button {
                                showHomeFlagsSheet = true
                            } label: {
                                Text("+\(homeCountryCodes.count - visibleHomeCountryCodes.count)")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.black.opacity(0.72))
                                    .frame(minWidth: 28, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text("profile.header.home_flags"))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .center)
                }
            }
        }
    }

    private var headerBackground: some View {
        GeometryReader { proxy in
            Image("profile_header")
                .resizable()
                .scaledToFill()
                .frame(
                    width: proxy.size.width * 1.9,
                    height: proxy.size.height * 1.36
                )
                .offset(
                    x: -proxy.size.width * 0.34,
                    y: -proxy.size.height * 0.04
                )
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipped()
        }
    }

    private func presentBadgeToast(_ badge: ProfileBadge) {
        selectedBadge = badge

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_300_000_000)
            if selectedBadge?.id == badge.id {
                selectedBadge = nil
            }
        }
    }

    private func badgeToast(_ badge: ProfileBadge) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Group {
                if let labelText = badge.labelText {
                    Text(labelText)
                        .font(.system(size: 12, weight: .black, design: .rounded))
                        .foregroundStyle(badgeArtworkForegroundStyle)
                        .minimumScaleFactor(0.7)
                        .lineLimit(1)
                } else if badge.assetNames.isEmpty {
                    Text(badge.emoji ?? "✨")
                        .font(.system(size: 22))
                        .foregroundStyle(badgeArtworkForegroundStyle)
                } else if badge.assetNames.count == 1, let assetName = badge.assetNames.first {
                    Image(assetName)
                        .renderingMode(.template)
                        .resizable()
                        .scaledToFit()
                        .foregroundStyle(badgeArtworkForegroundStyle)
                        .padding(5)
                } else {
                    HStack(spacing: 2) {
                        ForEach(badge.assetNames, id: \.self) { assetName in
                            Image(assetName)
                                .renderingMode(.template)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 10, height: 10)
                                .foregroundStyle(badgeArtworkForegroundStyle)
                        }
                    }
                }
            }
            .frame(width: 30, height: 30)

            VStack(alignment: .leading, spacing: 2) {
                Text(badge.title)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.black)

                Text(badge.subtitle)
                    .font(.caption)
                    .foregroundStyle(.black.opacity(0.72))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: 220, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white.opacity(0.94))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(displayTint(for: badge).opacity(hasGoldBadgeState ? 0.62 : 0.34), lineWidth: hasGoldBadgeState ? 1.3 : 1)
                )
        )
        .shadow(color: .black.opacity(0.12), radius: 10, y: 5)
    }

    private func displayTint(for badge: ProfileBadge) -> Color {
        hasGoldBadgeState ? goldBadgeTint : badge.tint
    }

    private var badgeArtworkForegroundStyle: Color {
        hasGoldBadgeState ? Color(red: 0.38, green: 0.25, blue: 0.04) : Color.black.opacity(0.84)
    }

    private var ctaButton: some View {
        Button(action: onToggleFriend) {
            HStack(spacing: 5) {
                if isFriendActionPending {
                    ProgressView()
                        .controlSize(.small)
                } else if effectiveState != .requestSent {
                    Image(systemName: relationshipIcon)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(effectiveState == .friends ? friendshipGreen : relationshipForeground)
                        .accessibilityHidden(true)
                }

                Text(buttonLabel(for: effectiveState))
                    .font(.caption.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                if opensFriendshipDrawer {
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.ink.opacity(0.55))
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(minHeight: 44)
            .foregroundStyle(relationshipForeground)
            .background(
                relationshipBackground,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(opensFriendshipDrawer ? Theme.ink.opacity(0.18) : .clear, lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isFriendActionPending)
        .padding(.top, 2)
    }

    private var opensFriendshipDrawer: Bool {
        effectiveState == .friends || effectiveState == .requestSent
    }

    private var relationshipIcon: String {
        switch effectiveState {
        case .friends: "checkmark"
        case .requestSent: "clock"
        case .requestReceived: "checkmark"
        case .none: "person.badge.plus"
        case .selfProfile: "person"
        }
    }

    private var friendshipGreen: Color {
        Color(red: 0.20, green: 0.42, blue: 0.29)
    }

    private var relationshipBackground: Color {
        opensFriendshipDrawer ? Theme.controlPaper : Theme.ink
    }

    private var relationshipForeground: Color {
        opensFriendshipDrawer ? Theme.ink : .white
    }

    // MARK: - Avatar

    private var avatarView: some View {
        Group {
            if let urlString = profile?.avatarUrl,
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
                            .foregroundColor(.black)
                    } else {
                        ZStack {
                            Circle()
                                .fill(Color.gray.opacity(0.15))
                            ProgressView()
                        }
                    }
                }
                .processors([
                    ImageProcessors.Resize(size: CGSize(width: 300, height: 300))
                ])
                .priority(.high)

            } else {
                Image(systemName: "person.crop.circle.fill")
                    .resizable()
                    .scaledToFill()
                    .foregroundColor(.black)
            }
        }
        .clipShape(Circle())
        .overlay(
            Circle()
                .stroke(.white.opacity(0.8), lineWidth: 3)
        )
        .shadow(radius: 6)
        .onAppear {
            logAvatarSelection(reason: "appear")
        }
        .onChange(of: profile?.avatarUrl) { _, _ in
            logAvatarSelection(reason: "avatar_url_changed")
        }
    }

    private func logAvatarSelection(reason: String) {
        SocialFeedDebug.log(
            "profile.header.avatar.selection reason=\(reason) user=\(profile?.id.uuidString ?? "nil") " +
            "username=\(logField(username.isEmpty ? profile?.username : username)) avatar=\(logField(profile?.avatarUrl))"
        )
    }

    private func logField(_ value: String?) -> String {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "nil" : trimmed
    }

    private func buttonLabel(for state: RelationshipState) -> String {
        switch state {
        case .none:
            return String(localized: "profile.header.add_friend")
        case .requestSent:
            return String(localized: "friend_requests.requested")
        case .requestReceived:
            return String(localized: "profile.header.accept")
        case .friends:
            return String(localized: "friends.section.title")
        case .selfProfile:
            return ""
        }
    }

    private func flagEmoji(for countryCode: String) -> String {
        countryCode
            .uppercased()
            .unicodeScalars
            .compactMap { UnicodeScalar(127397 + $0.value) }
            .map { String($0) }
            .joined()
    }

    private func countryName(for code: String) -> String {
        let upper = code.uppercased()
        switch upper {
        case "US":
            return String(localized: "country.short.us")
        case "GB":
            return String(localized: "country.short.gb")
        case "PS":
            return String(localized: "country.short.ps")
        case "AE":
            return String(localized: "country.short.ae")
        case "CD":
            return String(localized: "country.short.cd")
        case "CF":
            return String(localized: "country.short.cf")
        default:
            break
        }
        let locale = Locale.autoupdatingCurrent
        return locale.localizedString(forRegionCode: upper) ?? upper
    }

}

private struct CountryCodesSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let countryCodes: [String]
    let onOpenCountry: (String) -> Void

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.pageBackground("travel4")
                    .ignoresSafeArea()

                VStack(spacing: 0) {
                    Theme.titleBanner(title)

                    ScrollView {
                        LazyVStack(spacing: 14) {
                            ForEach(countryCodes, id: \.self) { code in
                                Button {
                                    dismiss()
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                        onOpenCountry(code)
                                    }
                                } label: {
                                    HStack(spacing: 14) {
                                        Text(flagEmoji(for: code))
                                            .font(.title2)

                                        Text(countryName(for: code))
                                            .font(.headline)
                                            .foregroundStyle(.black)

                                        Spacer()

                                        Image(systemName: "chevron.right")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.black.opacity(0.45))
                                    }
                                    .padding(16)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(
                                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                                            .fill(Color(red: 0.97, green: 0.95, blue: 0.90).opacity(0.92))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                                    .stroke(.white.opacity(0.35), lineWidth: 1)
                                            )
                                    )
                                    .shadow(color: .black.opacity(0.08), radius: 5, y: 3)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 14)
                        .padding(.bottom, 24)
                    }
                    .background(
                        Image("country-list")
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 26, style: .continuous)
                            .stroke(Color.black.opacity(0.06), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.15), radius: 12, y: 6)
                    .padding(.horizontal, 16)
                    .padding(.top, 16)

                    Spacer()
                }
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .navigationBar)
            .overlay(alignment: .topLeading) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.black)
                        .frame(width: 44, height: 44)
                        .background(Theme.chromeIconButtonBackground(size: 44))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("common.close"))
                .padding(.leading, 16)
                .padding(.top, 12)
            }
        }
        .presentationDragIndicator(.visible)
    }

    private func flagEmoji(for countryCode: String) -> String {
        countryCode
            .uppercased()
            .unicodeScalars
            .compactMap { UnicodeScalar(127397 + $0.value) }
            .map { String($0) }
            .joined()
    }

    private func countryName(for countryCode: String) -> String {
        let upper = countryCode.uppercased()
        switch upper {
        case "US":
            return String(localized: "country.short.us")
        case "GB":
            return String(localized: "country.short.gb")
        case "PS":
            return String(localized: "country.short.ps")
        case "AE":
            return String(localized: "country.short.ae")
        case "CD":
            return String(localized: "country.short.cd")
        case "CF":
            return String(localized: "country.short.cf")
        default:
            return Locale.autoupdatingCurrent.localizedString(forRegionCode: upper) ?? upper
        }
    }
}
