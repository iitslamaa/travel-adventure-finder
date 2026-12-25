//
//  ScoreCountryDrawerView.swift
//  TravelScoreriOS
//

import SwiftUI

struct ScoreCountryDrawerView: View {
    let country: Country
    let onDismiss: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                NavigationLink {
                    CountryDetailView(country: country)
                } label: {
                    HStack(spacing: 8) {
                        Text(country.flagEmoji)
                            .font(.system(size: 30))
                            .accessibilityHidden(true)

                        VStack(alignment: .leading, spacing: 3) {
                            Text(country.localizedDisplayName)
                                .font(.headline)
                                .foregroundStyle(Theme.ink)
                                .fixedSize(horizontal: false, vertical: true)

                            Text(country.isBootstrapPreview ? LocalizedStringKey("country_data.preview") : LocalizedStringKey("discovery.score_drawer.overall_score"))
                                .font(.caption)
                                .foregroundStyle(Theme.ink.opacity(0.75))
                        }
                        Spacer(minLength: 6)
                        if let score = country.score {
                            ScorePill(score: score, compact: true)
                        }
                        Image(systemName: "chevron.forward")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.ink)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                        .frame(width: 44, height: 44)
                        .background(Theme.chromeIconButtonBackground(size: 44))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("common.close"))
            }
            CountryMembershipActions(country: country)
            if let source = WorldGeoJSONLoader.detailBoundary(for: country.iso2)?.attribution,
               let url = URL(string: "https://iitslamaa.github.io/travel-adventure-finder/map-boundary-credits.html") {
                Link(destination: url) {
                    Text(verbatim: source).font(.caption2).underline()
                }
                .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: 420)
        .background(Theme.listCardBackground(corner: 24))
    }
}
