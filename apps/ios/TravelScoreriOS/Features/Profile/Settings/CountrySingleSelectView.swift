//
//  CountrySingleSelectView.swift
//  TravelScoreriOS
//
//  Created by Lama Yassine on 2/26/26.
//

import SwiftUI

struct CountrySingleSelectView: View {
    let title: String
    @Binding var selection: String?
    let allowedCodes: Set<String>?
    let excludedCodes: Set<String>

    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""
    @State private var draftSelection: String?
    @State private var hasChanges = false

    private let initialSelection: String?

    init(
        title: String,
        selection: Binding<String?>,
        allowedCodes: Set<String>? = nil,
        excludedCodes: Set<String> = []
    ) {
        self.title = title
        self._selection = selection
        self.initialSelection = selection.wrappedValue
        self._draftSelection = State(initialValue: selection.wrappedValue)
        self.allowedCodes = allowedCodes
        self.excludedCodes = Set(excludedCodes.map { $0.uppercased() })
    }

    private let countries: [(code: String, name: String)] =
        Locale.Region.isoRegions
            .compactMap { region -> (String, String)? in
                let code = region.identifier.uppercased()
                guard code.count == 2, code.allSatisfy(\.isLetter) else { return nil }
                let name = Locale.current.localizedString(forRegionCode: code)
                return name.map { (code, $0) }
            }
            .sorted { $0.1 < $1.1 }

    private var selectedCountry: (code: String, name: String)? {
        guard let draftSelection else { return nil }
        return countries.first { $0.code == draftSelection && matchesSearch($0) }
    }

    var body: some View {
        ProfileSelectionSheet(
            title: title,
            searchText: $searchText,
            onCancel: { dismiss() },
            onSave: {
                selection = draftSelection
                dismiss()
            },
            canSave: hasChanges
        ) {
            if let selectedCountry {
                Section(String(localized: "common.selected")) {
                    ProfileSelectionRow(title: selectedCountry.name, leading: countryCodeToFlag(selectedCountry.code), isSelected: true) {
                        toggleSelection(selectedCountry.code)
                    }
                }
            }
            ForEach(filteredCountries, id: \.code) { country in
                ProfileSelectionRow(title: country.name, leading: countryCodeToFlag(country.code)) {
                    toggleSelection(country.code)
                }
            }
        }
    }

    private var filteredCountries: [(code: String, name: String)] {
        let baseCountries: [(code: String, name: String)] = {
            let visibleCountries = countries.filter { !excludedCodes.contains($0.code.uppercased()) }

            guard let allowedCodes, !allowedCodes.isEmpty else { return visibleCountries }
            return visibleCountries.filter { allowedCodes.contains($0.code.uppercased()) }
        }()
        let unselectedCountries = baseCountries.filter { $0.code != draftSelection }

        return unselectedCountries.filter(matchesSearch)
    }

    private func matchesSearch(_ country: (code: String, name: String)) -> Bool {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).normalizedSearchKey
        return query.isEmpty || country.name.normalizedSearchKey.contains(query) || country.code.normalizedSearchKey.contains(query)
    }

    private func toggleSelection(_ code: String) {
        if draftSelection == code {
            draftSelection = nil
        } else {
            draftSelection = code
        }

        hasChanges = draftSelection != initialSelection
    }

    private func countryCodeToFlag(_ code: String) -> String {
        guard code.count == 2 else { return code }
        let base: UInt32 = 127397
        return code.unicodeScalars
            .compactMap { UnicodeScalar(base + $0.value) }
            .map { String($0) }
            .joined()
    }
}
