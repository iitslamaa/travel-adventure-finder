//
//  AddLanguageView.swift
//  TravelScoreriOS
//

import SwiftUI

struct AddLanguageView: View {

    @Environment(\.dismiss) private var dismiss

    @State private var searchText = ""

    let selectedLanguages: [LanguageEntry]
    let onSelect: (LanguageEntry) -> Void

    private var languages: [AppLanguage] {
        let filtered = LanguageRepository.shared.allLanguages.filter {
            guard !searchText.isEmpty else { return true }
            return LanguageRepository.shared.matchesSearchQuery(searchText, language: $0)
        }

        var seenTravelCodes: Set<String> = []

        return filtered.compactMap { language in
            let canonicalCode = LanguageRepository.shared.canonicalLanguageCode(for: language.travelLanguageCode)
                ?? language.travelLanguageCode

            guard seenTravelCodes.insert(canonicalCode).inserted else {
                return nil
            }

            return language
        }
    }

    private var selectedLanguageEntries: [LanguageEntry] {
        selectedLanguages.filter { entry in
            let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).normalizedSearchKey
            return query.isEmpty || LanguageRepository.shared.localizedDisplayName(for: entry.canonicalCode).normalizedSearchKey.contains(query)
                || entry.canonicalCode.normalizedSearchKey.contains(query)
        }.sorted {
            LanguageRepository.shared.localizedDisplayName(for: $0.canonicalCode)
                < LanguageRepository.shared.localizedDisplayName(for: $1.canonicalCode)
        }
    }

    private var availableLanguages: [AppLanguage] {
        let selectedCodes = Set(selectedLanguages.map(\.canonicalCode))
        return languages.filter { language in
            let canonicalCode = LanguageRepository.shared.canonicalLanguageCode(for: language.travelLanguageCode)
                ?? language.travelLanguageCode
            return !selectedCodes.contains(canonicalCode)
        }
    }

    var body: some View {
        ProfileSelectionSheet(
            title: String(localized: "profile.settings.languages.select"),
            searchText: $searchText,
            onCancel: { dismiss() }
        ) {
            if !selectedLanguageEntries.isEmpty {
                Section(String(localized: "common.selected")) {
                    ForEach(selectedLanguageEntries) { entry in
                        ProfileSelectionRow(
                            title: LanguageRepository.shared.localizedDisplayName(for: entry.canonicalCode),
                            subtitle: LanguageProficiency(storageValue: entry.proficiency).label,
                            isSelected: true
                        )
                    }
                }
            }
            ForEach(availableLanguages) { language in
                ProfileSelectionRow(title: LanguageRepository.shared.localizedDisplayName(for: language.travelLanguageCode)) {
                    onSelect(LanguageEntry(
                        name: language.travelLanguageCode,
                        proficiency: LanguageProficiency.fluent.storageValue
                    ))
                    dismiss()
                }
            }
        }
    }
}
