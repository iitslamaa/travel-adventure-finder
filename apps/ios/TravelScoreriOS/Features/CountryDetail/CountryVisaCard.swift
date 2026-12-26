//
//  CountryVisaCard.swift
//  TravelScoreriOS
//
//  Created by Lama Yassine on 2/15/26.
//

import Foundation
import SwiftUI

struct CountryVisaCard: View {
    let country: Country
    let weightPercentage: Int
    let isLoading: Bool
    let passportLabel: String
    let recommendedPassportLabel: String?
    let equalBestPassportLabels: [String]
    let showPassportRecommendation: Bool
    let showsPassportSetupPrompt: Bool
    let onOpenPassportSettings: () -> Void

    private var equalBestPassportText: String? {
        guard recommendedPassportLabel == nil else { return nil }
        let labels = equalBestPassportLabels

        guard labels.count >= 2 else { return nil }

        if labels.count == 2 {
            return String(format: String(localized: "country_detail.visa.either_passport_format"), locale: AppDisplayLocale.current, labels[0], labels[1])
        }

        let allButLast = labels.dropLast().joined(separator: ", ")
        return String(format: String(localized: "country_detail.visa.any_passport_format"), locale: AppDisplayLocale.current, allButLast, labels.last ?? "")
    }

    private func formattedVisaType(_ type: String) -> String {
        switch type {
        case "own_passport":
            return String(localized: "country_detail.visa.type.own_passport")
        case "freedom_of_movement":
            return String(localized: "country_detail.visa.type.freedom_of_movement")
        case "visa_free":
            return String(localized: "country_detail.visa.type.visa_free")
        case "visa_required":
            return String(localized: "country_detail.visa.type.visa_required")
        case "entry_permit":
            return String(localized: "country_detail.visa.type.entry_permit")
        default:
            return type.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    @State private var notesOverflow = false
    @State private var showsDetails = false

    private var title: String { String(localized: "country_detail.visa.title") }
    private var notes: String { CountryVisaHelpers.body(for: country, passportLabel: passportLabel) }

    var body: some View {
        if isLoading {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("country_detail.visa.title").font(.headline)
                    Spacer()
                    ProgressView().controlSize(.small)
                }
                Text("country_detail.visa.loading.title")
                    .font(.subheadline.weight(.semibold))
                Text("country_detail.visa.loading.subtitle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .countryDetailSummarySurface()
        } else if country.visaEaseScore != nil || country.visaType != nil {
            VStack(alignment: .leading, spacing: 10) {
                CountryDetailCardHeading(title: title, score: country.visaEaseScore)
                entrySummary
                if !notes.isEmpty {
                    CountryDetailTextPreview(text: notes, overflows: $notesOverflow)
                }
                passportSetupPrompt
                facts
                officialSource
                if !notes.isEmpty && notesOverflow {
                    CountryDetailMoreButton(accessibilityTitle: title) { showsDetails = true }
                }
            }
            .countryDetailSummarySurface()
            .sheet(isPresented: $showsDetails) {
                CountryDetailDetailsSheet(title: title) {
                    CountryDetailCardHeading(title: country.localizedDisplayName, score: country.visaEaseScore)
                    entrySummary
                    facts
                    Divider()
                    Text(notes)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                    officialSource
                }
            }
        }
    }

    @ViewBuilder private var entrySummary: some View {
        // The passport context and entry restriction never disappear into a
        // disclosure. They are more useful at a glance than a numerical score.
        Text(CountryVisaHelpers.headline(for: country, passportLabel: passportLabel))
            .font(.subheadline.weight(.semibold))
            .fixedSize(horizontal: false, vertical: true)
        Text(AppNumberFormatting.localizedDigits(in: String(format: String(localized: "country_detail.visa.passport_weight_format"), locale: AppDisplayLocale.current, passportLabel, weightPercentage)))
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        if showPassportRecommendation, let recommendedPassportLabel, !recommendedPassportLabel.isEmpty {
            Text(String(format: String(localized: "country_detail.visa.recommended_passport_format"), locale: AppDisplayLocale.current, recommendedPassportLabel))
                .font(.footnote.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
        } else if showPassportRecommendation, let equalBestPassportText {
            Text(equalBestPassportText)
                .font(.footnote.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var passportSetupPrompt: some View {
        if showsPassportSetupPrompt {
            Button(action: onOpenPassportSettings) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "person.text.rectangle")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.black.opacity(0.78))
                        .padding(.top, 2)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("country_detail.visa.passport_setup.using_us")
                            .font(.system(size: 14))
                            .foregroundStyle(.black)

                        Text("country_detail.visa.passport_setup.subtitle")
                            .font(.system(size: 13))
                            .foregroundStyle(.black.opacity(0.68))
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 8)

                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.black.opacity(0.5))
                        .padding(.top, 4)
                }
                .padding(14)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.black.opacity(0.05))
                )
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder private var facts: some View {
        if let type = country.visaType {
            Text(String(format: String(localized: "country_detail.visa.type_format"), locale: AppDisplayLocale.current, formattedVisaType(type)))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        if country.visaAllowedDays != nil || country.visaFeeUsd != nil {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 14) {
                    if let days = country.visaAllowedDays {
                        Text(stay(days)).fixedSize(horizontal: true, vertical: false)
                    }
                    if let fee = country.visaFeeUsd {
                        Text(feeLabel(fee)).fixedSize(horizontal: true, vertical: false)
                    }
                }
                VStack(alignment: .leading, spacing: 5) {
                    if let days = country.visaAllowedDays { Text(stay(days)) }
                    if let fee = country.visaFeeUsd { Text(feeLabel(fee)) }
                }
            }
            .font(.subheadline.weight(.semibold))
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func stay(_ days: Int) -> String {
        AppNumberFormatting.localizedDigits(in: String(format: String(localized: "country_detail.visa.allowed_stay_format"), locale: AppDisplayLocale.current, days))
    }

    private func feeLabel(_ fee: Double) -> String {
        AppNumberFormatting.localizedDigits(in: String(format: String(localized: "country_detail.visa.approx_fee_format"), locale: AppDisplayLocale.current, fee))
    }

    @ViewBuilder private var officialSource: some View {
        if let url = country.visaSourceUrl {
            Link(String(localized: "country_detail.visa.view_official_source"), destination: url)
                .font(.footnote.weight(.semibold))
        }
    }
}
