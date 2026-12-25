//
//  ProfileInfoSection.swift
//  TravelScoreriOS
//

import Foundation
import SwiftUI

struct ProfileInfoSection: View {

    let relationshipState: RelationshipState
    let viewedTraveledCountries: Set<String>
    let viewedBucketListCountries: Set<String>
    let orderedTraveledCountries: [String]
    let orderedBucketListCountries: [String]
    let mutualTraveledCountries: [String]
    let mutualBucketCountries: [String]
    let languages: [String]
    let travelMode: String?
    let travelStyle: String?
    let nextDestination: String?
    let currentCountry: String?
    let favoriteCountries: [String]
    let onOpenCountry: (String) -> Void
    @State private var expandedCountrySectionID: String? = nil

    var body: some View {
        LazyVStack(spacing: 20) {
            travelSnapshotSection
            languagesSection

            combinedPreferencesSection

            countriesSection
        }
        .padding(.vertical, 4)
    }

    private var travelSnapshotSection: some View {
        card(
            imageScale: 1.32,
            imageAnchor: .trailing,
            verticalPadding: 14,
            horizontalPadding: 14
        ) {
            ProfileTravelSnapshotCard(
                currentCountry: currentCountry,
                nextDestination: nextDestination,
                favoriteCountries: favoriteCountries,
                onOpenCountry: onOpenCountry
            )
        }
    }

    // MARK: - Languages

    private var languagesSection: some View {
        card(imageScale: 1.18, imageAnchor: .trailing) {
            VStack(alignment: .leading, spacing: 10) {
                sectionHeader(String(localized: "profile.info.languages"))

                if languages.isEmpty {
                    secondaryText(String(localized: "profile.settings.not_set"))
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(languages.enumerated()), id: \.offset) { index, language in
                            languageRow(language)
                                .padding(.vertical, 8)
                            if index < languages.count - 1 {
                                Divider().opacity(0.3)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Preferences

    private var combinedPreferencesSection: some View {
        card(imageScale: 1.18, imageAnchor: .trailing) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 16) {
                    preferenceColumn("profile.settings.travel.mode", value: travelMode)
                    preferenceColumn("profile.settings.travel.style", value: travelStyle)
                }
                VStack(alignment: .leading, spacing: 12) {
                    preferenceColumn("profile.settings.travel.mode", value: travelMode)
                    Divider().opacity(0.3)
                    preferenceColumn("profile.settings.travel.style", value: travelStyle)
                }
            }
        }
    }

    private func preferenceColumn(_ title: LocalizedStringKey, value: String?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.black.opacity(0.72))
            Text(value.flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "profile.settings.not_set"))
                .font(.headline)
                .foregroundStyle(.black)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Countries

    private var countriesSection: some View {
        VStack(spacing: 16) {

            if relationshipState == .selfProfile {

                CollapsibleCountrySection(
                    sectionID: "countries_traveled_self",
                    title: String(localized: "profile.info.countries_traveled"),
                    countryCodes: orderedTraveledCountries,
                    highlightColor: .gold,
                    isExpanded: expandedCountrySectionID == "countries_traveled_self",
                    onToggle: { toggleCountrySection("countries_traveled_self") }
                )

                CollapsibleCountrySection(
                    sectionID: "bucket_list_self",
                    title: String(localized: "profile.info.bucket_list"),
                    countryCodes: orderedBucketListCountries,
                    highlightColor: .blue,
                    isExpanded: expandedCountrySectionID == "bucket_list_self",
                    onToggle: { toggleCountrySection("bucket_list_self") }
                )

            } else if relationshipState == .friends {

                CollapsibleCountrySection(
                    sectionID: "countries_traveled_friends",
                    title: String(localized: "profile.info.countries_traveled"),
                    countryCodes: orderedTraveledCountries,
                    highlightColor: .gold,
                    mutualCountries: Set(mutualTraveledCountries),
                    isExpanded: expandedCountrySectionID == "countries_traveled_friends",
                    onToggle: { toggleCountrySection("countries_traveled_friends") }
                )

                CollapsibleCountrySection(
                    sectionID: "bucket_list_friends",
                    title: String(localized: "profile.info.bucket_list"),
                    countryCodes: orderedBucketListCountries,
                    highlightColor: .blue,
                    mutualCountries: Set(mutualBucketCountries),
                    isExpanded: expandedCountrySectionID == "bucket_list_friends",
                    onToggle: { toggleCountrySection("bucket_list_friends") }
                )

            } else {
                lockedProfileMessage
            }
        }
    }

    // MARK: - Reusable Components

    private func card<Content: View>(
        imageScale: CGFloat = 1,
        imageAnchor: UnitPoint = .center,
        verticalPadding: CGFloat = 22,
        horizontalPadding: CGFloat = 20,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .padding(.vertical, verticalPadding)
            .padding(.horizontal, horizontalPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                innerCardBackground(
                    corner: 24,
                    imageScale: imageScale,
                    imageAnchor: imageAnchor
                )
            )
            .background(
                Theme.profileCardBackground(corner: 22)
                    .padding(.horizontal, -10)
                    .padding(.vertical, -8)
            )
    }

    private func innerCardBackground(
        corner: CGFloat,
        imageScale: CGFloat = 1,
        imageAnchor: UnitPoint = .center
    ) -> some View {
        GeometryReader { proxy in
            ZStack {
                Image("profile_header")
                    .resizable()
                    .scaledToFill()
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .scaleEffect(imageScale, anchor: imageAnchor)
                    .clipped()

                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .fill(Color.white.opacity(0.18))
            }
            .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .stroke(.white.opacity(0.28), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.12), radius: 14, y: 8)
            .allowsHitTesting(false)
        }
    }
    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(.title3.weight(.semibold))
            .foregroundColor(.black)
    }

    private func secondaryText(_ text: String) -> some View {
        Text(text)
            .font(.headline)
            .foregroundColor(.black)
    }

    private func toggleCountrySection(_ sectionID: String) {
        if expandedCountrySectionID == sectionID {
            expandedCountrySectionID = nil
        } else {
            expandedCountrySectionID = sectionID
        }
    }

    private func languageRow(_ text: String) -> some View {
        let components = text.split(separator: "—").map { $0.trimmingCharacters(in: .whitespaces) }

        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(components.first ?? "")
                .font(.body.weight(.medium))
                .foregroundColor(.black)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 8)

            if components.count > 1 {
                Text(components[1])
                    .font(.subheadline)
                    .foregroundStyle(.black.opacity(0.72))
                    .multilineTextAlignment(.trailing)
            }
        }
    }

    private func infoRow(title: String, value: String) -> some View {
        HStack {
            Text(title)
                .font(.headline.weight(.semibold))

            Spacer()

            Text(value)
                .font(.headline)
                .lineLimit(1)
        }
    }

    private var subtleDivider: some View {
        Divider()
            .opacity(0.08)
    }

    // MARK: - Helpers

    private func formattedCountry(_ code: String) -> String {
        let upper = code.uppercased()
        return "\(countryName(for: upper)) \(flagEmoji(for: upper))"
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
            break
        }
        let locale = Locale.autoupdatingCurrent
        return locale.localizedString(forRegionCode: upper) ?? upper
    }

    private var lockedProfileMessage: some View {
        card {
            VStack(spacing: 12) {
                Image(systemName: "lock.fill")
                    .font(.title3)
                    .foregroundColor(.black)

                Text("profile.info.locked_message")
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .foregroundColor(.black)
            }
            .frame(maxWidth: .infinity)
        }
    }
}
