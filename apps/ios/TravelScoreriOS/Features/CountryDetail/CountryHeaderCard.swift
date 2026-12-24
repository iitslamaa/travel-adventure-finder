//
//  CountryHeaderCard.swift
//  TravelScoreriOS
//
//  Created by Lama Yassine on 2/15/26.
//

import Foundation
import SwiftUI

struct CountryHeaderCard: View {
    let country: Country

    var body: some View {
        VStack(spacing: 16) {
            header
            CountryMembershipActions(country: country)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.countryDetailCardBackground(corner: 22))
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(country.flagEmoji)
                .font(.system(size: 48))

            VStack(alignment: .leading, spacing: 6) {
                Text(country.localizedDisplayName)
                    .font(.title2)
                    .bold()
                    .fixedSize(horizontal: false, vertical: true)

                if country.isBootstrapPreview {
                    Text("country_data.preview")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let regionLabel = country.localizedRegionLabel {
                    Text(regionLabel)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Spacer()

            if let score = country.score {
                Text(AppNumberFormatting.integerString(score))
                    .font(.title2.bold())
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(
                        Capsule()
                            .fill(CountryScoreStyling.backgroundColor(for: score))
                    )
                    .overlay(
                        Capsule()
                            .stroke(CountryScoreStyling.borderColor(for: score), lineWidth: 1)
                    )
            } else {
                Text("—")
                    .font(.title2.bold())
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(
                        Capsule()
                            .fill(Color.gray.opacity(0.15))
                    )
                    .overlay(
                        Capsule()
                            .stroke(Color.gray.opacity(0.3), lineWidth: 1)
                    )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
