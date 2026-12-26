//
//  CountryAdvisoryCard.swift
//  TravelScoreriOS
//
//  Created by Lama Yassine on 2/15/26.
//

import Foundation
import SwiftUI

struct CountryAdvisoryCard: View {
    let country: Country
    let weightPercentage: Int
    @State private var summaryOverflows = false
    @State private var showsDetails = false

    private var title: String { String(localized: "country_detail.advisory.title") }

    private var advisoryLevel: Int? {
        guard let advisoryScore = country.advisoryScore else { return nil }
        switch advisoryScore {
        case 88...: return 1
        case 63...: return 2
        case 38...: return 3
        default: return 4
        }
    }

    private var headline: String { CountryTextHelpers.advisorySummary(level: advisoryLevel) }

    private var sourceSummary: String? {
        guard let raw = country.advisorySummary else { return nil }
        let clean = CountryTextHelpers.cleanAdvisory(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty || clean == headline ? nil : clean
    }

    var body: some View {
        if let advisoryScore = country.advisoryScore {
            VStack(alignment: .leading, spacing: 10) {
                CountryDetailCardHeading(title: title, score: advisoryScore)

                // Always show the entire localized severity statement, even
                // for level 3/4 warnings and very large accessibility text.
                Text(headline)
                    .font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)

                if let sourceSummary {
                    CountryDetailTextPreview(text: sourceSummary, overflows: $summaryOverflows)
                }

                sourceInformation

                if sourceSummary != nil && summaryOverflows {
                    CountryDetailMoreButton(accessibilityTitle: title) { showsDetails = true }
                }
            }
            .countryDetailSummarySurface()
            .sheet(isPresented: $showsDetails) {
                CountryDetailDetailsSheet(title: title) {
                    CountryDetailCardHeading(title: country.localizedDisplayName, score: advisoryScore)
                    Text(headline)
                        .font(.subheadline.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    if let sourceSummary {
                        Text(sourceSummary)
                            .font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    sourceInformation
                }
            }
        }
    }

    @ViewBuilder private var sourceInformation: some View {
        if let updated = country.advisoryUpdatedAt, !updated.isEmpty {
            let localizedDate = AppDateFormatting.localizedDisplayDate(from: updated) ?? updated
            Text(String(format: String(localized: "country_detail.advisory.last_updated_format"), locale: AppDisplayLocale.current, localizedDate))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let url = country.advisoryUrl {
            Link(String(localized: "country_detail.advisory.view_official"), destination: url)
                .font(.footnote.weight(.semibold))
        }
        Text(AppNumberFormatting.localizedDigits(in: String(format: String(localized: "country_detail.advisory.source_weight_format"), locale: AppDisplayLocale.current, weightPercentage)))
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
