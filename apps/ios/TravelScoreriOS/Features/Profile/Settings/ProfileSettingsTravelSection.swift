//
//  ProfileSettingsTravelSection.swift
//  TravelScoreriOS
//
//  Created by Lama Yassine on 2/14/26.
//

import Foundation
import SwiftUI

struct ProfileSettingsTravelSection: View {

    @Binding var travelMode: TravelMode?
    @Binding var travelStyle: TravelStyle?
    @Binding var defaultCurrencyCode: String

    @Binding var showTravelModeDialog: Bool
    @Binding var showTravelStyleDialog: Bool
    @Binding var showDefaultCurrencyPicker: Bool

    var body: some View {
        SectionCard(title: String(localized: "profile.settings.travel.title")) {
            VStack(spacing: 0) {
                Button {
                    showTravelModeDialog = true
                } label: {
                    HStack(spacing: 12) {
                        Text("profile.settings.travel.mode")
                            .foregroundStyle(.primary)

                        Spacer()

                        Text(travelMode?.label ?? String(localized: "profile.settings.not_set"))
                            .font(.subheadline)
                            .multilineTextAlignment(.trailing)
                            .foregroundStyle(Theme.ink.opacity(0.72))

                        Image(systemName: "chevron.right")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 10)
                    .frame(minHeight: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Divider()
                    .opacity(0.18)

                Button {
                    showTravelStyleDialog = true
                } label: {
                    HStack(spacing: 12) {
                        Text("profile.settings.travel.style")
                            .foregroundStyle(.primary)

                        Spacer()

                        Text(travelStyle?.label ?? String(localized: "profile.settings.not_set"))
                            .font(.subheadline)
                            .multilineTextAlignment(.trailing)
                            .foregroundStyle(Theme.ink.opacity(0.72))

                        Image(systemName: "chevron.right")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 10)
                    .frame(minHeight: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Divider()
                    .opacity(0.18)

                Button {
                    showDefaultCurrencyPicker = true
                } label: {
                    HStack(spacing: 12) {
                        Text("profile.settings.default_currency")
                            .foregroundStyle(.primary)

                        Spacer()

                        Text("\(AppCurrencyCatalog.displayName(for: defaultCurrencyCode)) (\(defaultCurrencyCode))")
                            .font(.subheadline)
                            .foregroundStyle(Theme.ink.opacity(0.72))
                            .multilineTextAlignment(.trailing)

                        Image(systemName: "chevron.right")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 10)
                    .frame(minHeight: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}
