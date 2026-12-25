//
//  CountryMultiSelectView.swift
//  TravelScoreriOS
//

import SwiftUI

struct CountryMultiSelectView: View {
    let title: String
    let subtitle: String?
    @Binding var selection: Set<String>
    let excludedCodes: Set<String>

    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""
    @State private var draftSelection: Set<String>
    private var hasChanges: Bool { draftSelection != initialSelection }

    private let initialSelection: Set<String>

    init(
        title: String,
        subtitle: String? = nil,
        selection: Binding<Set<String>>,
        excludedCodes: Set<String> = []
    ) {
        self.title = title
        self.subtitle = subtitle
        self._selection = selection
        self.initialSelection = selection.wrappedValue
        self._draftSelection = State(initialValue: selection.wrappedValue)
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

    private var selectedCountries: [(code: String, name: String)] {
        countries
            .filter { draftSelection.contains($0.code) && !excludedCodes.contains($0.code.uppercased()) && matchesSearch($0) }
            .sorted { $0.name < $1.name }
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {

                if let subtitle {
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 24)
                }

                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)

                    TextField("profile.settings.search_countries", text: $searchText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if !searchText.isEmpty {
                        Button { searchText = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                .frame(width: 44, height: 44)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("common.clear"))
                    }
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 48)
                .background(Color(.systemGray6))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.horizontal, 16)

                List {
                    if !selectedCountries.isEmpty {
                        Section(String(localized: "common.selected")) {
                            ForEach(selectedCountries, id: \.code) { country in
                                Button {
                                    toggleSelection(country.code)
                                } label: {
                                    HStack(spacing: 12) {
                                        Text(countryCodeToFlag(country.code))
                                            .font(.title3)

                                        Text(country.name)

                                        Spacer()

                                        Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                                    }
                                    .padding(.vertical, 8)
                                }
                            }
                        }
                    }

                    ForEach(filteredCountries, id: \.code) { country in
                        Button {
                            toggleSelection(country.code)
                        } label: {
                            HStack(spacing: 12) {
                                Text(countryCodeToFlag(country.code))
                                    .font(.title3)

                                Text(country.name)

                                Spacer()

                                if draftSelection.contains(country.code) {
                                    Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                                }
                            }
                            .padding(.vertical, 8)
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .scrollDismissesKeyboard(.interactively)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("common.save") {
                        selection = draftSelection
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .foregroundStyle(hasChanges ? .blue : .secondary)
                    .disabled(!hasChanges)
                }

                ToolbarItem(placement: .cancellationAction) {
                    Button("common.cancel") {
                        dismiss()
                    }
                }
            }
        }
    }

    private var filteredCountries: [(code: String, name: String)] {
        let visibleCountries = countries.filter { !excludedCodes.contains($0.code.uppercased()) }
        let unselectedCountries = visibleCountries.filter { !draftSelection.contains($0.code) }

        return unselectedCountries.filter(matchesSearch)
    }

    private func matchesSearch(_ country: (code: String, name: String)) -> Bool {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).normalizedSearchKey
        return query.isEmpty || country.name.normalizedSearchKey.contains(query) || country.code.normalizedSearchKey.contains(query)
    }

    private func toggleSelection(_ code: String) {
        if draftSelection.contains(code) {
            draftSelection.remove(code)
        } else {
            draftSelection.insert(code)
        }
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
