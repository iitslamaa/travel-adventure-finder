//
//  CountrySeasonalityCard.swift
//  TravelScoreriOS
//
//  Created by Lama Yassine on 2/15/26.
//

import Foundation
import SwiftUI

struct CountrySeasonalityCard: View {
    @EnvironmentObject private var weightsStore: ScoreWeightsStore
    let country: Country
    let weightPercentage: Int
    @State private var notesOverflow = false
    @State private var showsDetails = false

    private var score: Int? { country.resolvedSeasonalityScore(for: weightsStore.selectedMonth) }
    private var title: String {
        String(format: String(localized: "country_detail.seasonality.title_format"), locale: AppDisplayLocale.current, CountrySeasonalityHelpers.fullMonthName(for: weightsStore.selectedMonth))
    }
    private var headline: String { CountrySeasonalityHelpers.headline(for: country, selectedMonth: weightsStore.selectedMonth) }
    private var notes: String { CountrySeasonalityHelpers.body(for: country, selectedMonth: weightsStore.selectedMonth) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            CountryDetailCardHeading(title: title, score: score)
            Text(headline)
                .font(.subheadline.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            if !notes.isEmpty {
                CountryDetailTextPreview(text: notes, overflows: $notesOverflow)
            }
            bestMonths
            footer
            if !notes.isEmpty && notesOverflow {
                CountryDetailMoreButton(accessibilityTitle: title) { showsDetails = true }
            }
        }
        .countryDetailSummarySurface()
        .sheet(isPresented: $showsDetails) {
            CountryDetailDetailsSheet(title: title) {
                CountryDetailCardHeading(title: country.localizedDisplayName, score: score)
                Text(headline).font(.subheadline.weight(.semibold))
                Text(notes).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                bestMonths
                footer
            }
        }
    }

    @ViewBuilder private var bestMonths: some View {
        if let months = country.seasonalityBestMonths, !months.isEmpty {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    Text("country_detail.seasonality.best_months")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                    ForEach(months, id: \.self) { month in
                        monthChip(month).fixedSize()
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("country_detail.seasonality.best_months")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 70), spacing: 6, alignment: .leading)], alignment: .leading, spacing: 6) {
                        ForEach(months, id: \.self) { month in
                            monthChip(month)
                        }
                    }
                }
            }
        }
    }

    private func monthChip(_ month: Int) -> some View {
        Text(CountrySeasonalityHelpers.shortMonthName(for: month))
            .font(.caption2)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Capsule().fill(Color.secondary.opacity(0.1)))
            .fixedSize(horizontal: false, vertical: true)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(AppNumberFormatting.localizedDigits(in: String(format: String(localized: "country_detail.seasonality.weight_format"), locale: AppDisplayLocale.current, weightPercentage)))
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("country_detail.seasonality.footer")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
