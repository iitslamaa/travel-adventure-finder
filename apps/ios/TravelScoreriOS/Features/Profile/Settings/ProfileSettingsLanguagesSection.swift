//
//  ProfileSettingsLanguagesSection.swift
//  TravelScoreriOS
//
//  Created by Lama Yassine on 2/14/26.
//

import Foundation
import SwiftUI

struct ProfileSettingsLanguagesSection: View {

    @Binding var languages: [LanguageEntry]
    @Binding var showAddLanguage: Bool

    private func displayName(for entry: LanguageEntry) -> String {
        LanguageRepository.shared.localizedDisplayName(for: entry.canonicalCode)
    }

    var body: some View {
        SectionCard(title: String(localized: "profile.settings.languages.title")) {

            VStack(spacing: 0) {

                if languages.isEmpty {
                    Text("profile.settings.languages.empty")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 12)
                } else {
                    ForEach(languages) { entry in
                        VStack(spacing: 8) {

                            HStack {
                                Text(displayName(for: entry))
                                    .foregroundStyle(.primary)

                                Spacer()

                                Button {
                                    languages.removeAll { $0.id == entry.id }
                                } label: {
                                    Image(systemName: "minus.circle.fill")
                                        .foregroundStyle(.red)
                                        .frame(width: 44, height: 44)
                                }
                                .buttonStyle(.plain)
                            }

                            Picker(
                                String(localized: "profile.settings.languages.proficiency"),
                                selection: Binding(
                                    get: { languages.first { $0.id == entry.id }?.proficiency ?? entry.proficiency },
                                    set: { value in
                                        if let index = languages.firstIndex(where: { $0.id == entry.id }) {
                                            languages[index].proficiency = value
                                        }
                                    }
                                )
                            ) {
                                ForEach(LanguageProficiency.allCases) { proficiency in
                                    Text(proficiency.label).tag(proficiency.storageValue)
                                }
                            }
                            .pickerStyle(.menu)
                            .frame(minHeight: 44)
                        }
                        .padding(.vertical, 14)

                        if entry.id != languages.last?.id {
                            Divider().opacity(0.18)
                        }
                    }
                }

                Spacer(minLength: 8)

                Button {
                    showAddLanguage = true
                } label: {
                    Label("profile.settings.languages.add", systemImage: "plus")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
            }
        }
    }
}
