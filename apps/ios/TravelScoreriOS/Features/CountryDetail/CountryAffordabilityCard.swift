//
//  CountryAffordabilityCard.swift
//  TravelScoreriOS
//
//  Created by Lama Yassine on 2/23/26.
//

import Foundation
import SwiftUI

struct CountryAffordabilityCard: View {
    @EnvironmentObject private var currencyPreferenceStore: CurrencyPreferenceStore
    let country: Country
    let weightPercentage: Int
    @State private var explanationOverflows = false
    @State private var showsDetails = false

    private var title: String { String(localized: "country_detail.affordability.title") }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            CountryDetailCardHeading(title: title, score: country.affordabilityScore)
            if let headline = country.affordabilityHeadline {
                Text(headline)
                    .font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let body = country.affordabilityBody, !body.isEmpty {
                CountryDetailTextPreview(text: body, overflows: $explanationOverflows)
            }
            spending
            footer
            if country.affordabilityBody?.isEmpty == false && explanationOverflows {
                CountryDetailMoreButton(accessibilityTitle: title) { showsDetails = true }
            }
        }
        .countryDetailSummarySurface()
        .sheet(isPresented: $showsDetails) {
            CountryDetailDetailsSheet(title: title) {
                CountryDetailCardHeading(title: country.localizedDisplayName, score: country.affordabilityScore)
                if let headline = country.affordabilityHeadline {
                    Text(headline).font(.subheadline.weight(.semibold))
                }
                if let body = country.affordabilityBody {
                    Text(body).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                }
                spending
                footer
            }
        }
    }

    @ViewBuilder private var spending: some View {
        if let total = country.dailySpendTotalUsd {
            VStack(alignment: .leading, spacing: 3) {
                Text("country_detail.affordability.daily_total")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                amount(total, font: .title2.weight(.bold), size: 22)
            }
        }
        if let hotel = country.dailySpendHotelUsd {
            affordabilityLine(title: String(localized: "country_detail.affordability.hotel_per_night"), amountUSD: hotel)
        }
        if let hostel = country.dailySpendHostelUsd {
            affordabilityLine(title: String(localized: "country_detail.affordability.hostel_per_night"), amountUSD: hostel)
        }
        if let food = country.dailySpendFoodUsd {
            affordabilityLine(title: String(localized: "country_detail.affordability.food_per_day"), amountUSD: food)
        }
        if let activities = country.dailySpendActivitiesUsd {
            affordabilityLine(title: String(localized: "country_detail.affordability.activities_per_day"), amountUSD: activities)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(AppNumberFormatting.localizedDigits(in: String(format: String(localized: "country_detail.affordability.estimated_daily_cost_format"), locale: AppDisplayLocale.current, weightPercentage)))
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("country_detail.affordability.footer")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func amount(_ amountUSD: Double, font: Font = .subheadline.weight(.semibold), size: CGFloat = 15) -> some View {
        AppCurrencyAmountLabel(
            usdAmount: amountUSD,
            requestedCurrencyCode: currencyPreferenceStore.defaultCurrencyCode,
            snapshot: currencyPreferenceStore.exchangeRateSnapshot,
            font: font,
            fontSize: size,
            color: .primary,
            maximumFractionDigits: 0
        )
    }

    private func affordabilityLine(title: String, amountUSD: Double) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title).fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 8)
                amount(amountUSD).fixedSize()
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fixedSize(horizontal: false, vertical: true)
                amount(amountUSD)
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
    }
}
