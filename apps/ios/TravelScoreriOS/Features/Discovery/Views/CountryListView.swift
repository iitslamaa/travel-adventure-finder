//
//  CountryListView.swift
//  TravelScoreriOS
//
//  Created by Lama Yassine on 11/10/25.
//

import SwiftUI

enum SortOrder {
    case ascending
    case descending
}

enum CountryListMode {
    case discovery
    case picker(
        kind: PlanningListKind,
        selectedIds: Set<String>,
        otherSelectedIds: Set<String>,
        onSelect: (Country) -> Void
    )
}

struct CountryListView: View {

    let showsSearchBar: Bool
    @Binding var searchText: String
    let countries: [Country]
    var appliesWeighting: Bool = true
    @Binding var sort: CountrySort
    @Binding var sortOrder: SortOrder
    var mode: CountryListMode = .discovery

    @EnvironmentObject private var weightsStore: ScoreWeightsStore
    @Environment(\.floatingTabBarInset) private var floatingTabBarInset
    @Environment(\.locale) private var locale

    private struct SearchEntry {
        let country: Country
        let name: String
        let searchNames: [String]
    }

    @State private var searchEntries: [SearchEntry] = []
    @State private var visibleCountries: [Country] = []
    @State private var selectedCountry: Country?
    @FocusState private var isSearchFocused: Bool

    private func rebuildSearchIndex() {
        let weights = weightsStore.weights
        let month = weightsStore.selectedMonth
        searchEntries = countries.map { rawCountry in
            let country = appliesWeighting
                ? rawCountry.applyingOverallScore(using: weights, selectedMonth: month)
                : rawCountry
            let names = country.localizedSearchableNames
            return SearchEntry(
                country: country,
                name: names.first ?? country.name,
                searchNames: names.map(\.normalizedSearchKey)
            )
        }
        scheduleRecomputeVisible()
    }

    private func scheduleRecomputeVisible() {
        let query = searchText.normalizedSearchKey
        let matches = query.isEmpty ? searchEntries : searchEntries.filter { entry in
            entry.searchNames.contains { $0.contains(query) }
        }

        let sorted: [SearchEntry]
        switch sort {
        case .name:
            let ascending = matches.sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
            sorted = sortOrder == .ascending ? ascending : Array(ascending.reversed())
        case .score:
            sorted = matches.sorted { lhs, rhs in
                switch (lhs.country.score, rhs.country.score) {
                case let (a?, b?) where a != b:
                    return sortOrder == .ascending ? a < b : a > b
                case (_?, nil): return true
                case (nil, _?): return false
                default:
                    return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
                }
            }
        }
        let result = sorted.map(\.country)
        if visibleCountries != result { visibleCountries = result }
    }

    var body: some View {
        VStack(spacing: 0) {
            if showsSearchBar {
                searchBar
            }

            if countries.first?.isBootstrapPreview == true {
                Text("country_data.preview")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
            }
            if case .discovery = mode {
                HStack(spacing: 12) {
                    Spacer(minLength: 0)
                    Label(PlanningListKind.bucket.title, systemImage: PlanningListKind.bucket.icon)
                    Label(PlanningListKind.visited.shortTitle, systemImage: PlanningListKind.visited.icon)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(Theme.ink.opacity(0.84))
                .padding(.horizontal, 16)
                .padding(.vertical, 4)
                .accessibilityHidden(true)
            }
            countryScroll
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.vertical, 8)
        .background(backgroundView)
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .stroke(Color.black.opacity(0.06), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.15), radius: 12, y: 6)
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity)
        .navigationDestination(item: $selectedCountry) { country in
            CountryDetailView(country: country)
        }
        .onAppear { rebuildSearchIndex() }
        .onChange(of: searchText) { _, _ in scheduleRecomputeVisible() }
        .onChange(of: sort) { _, _ in scheduleRecomputeVisible() }
        .onChange(of: sortOrder) { _, _ in scheduleRecomputeVisible() }
        .onChange(of: countries) { _, _ in rebuildSearchIndex() }
        .onChange(of: locale) { _, _ in rebuildSearchIndex() }
        .onChange(of: weightsStore.weights) { _, _ in
            if appliesWeighting { rebuildSearchIndex() }
        }
        .onChange(of: weightsStore.selectedMonth) { _, _ in
            if appliesWeighting { rebuildSearchIndex() }
        }
    }

    private var searchBar: some View {
        LocalFloatingSearchBar(
            text: $searchText,
            isFocused: $isSearchFocused
        )
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    private var countryScroll: some View {
        List {
            if visibleCountries.isEmpty && !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ContentUnavailableView.search(text: searchText)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
            ForEach(visibleCountries, id: \.id) { country in
                row(for: country)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 5, leading: 10, bottom: 5, trailing: 10))
                    .listRowBackground(Color.clear)
            }
            if floatingTabBarInset > 0 {
                Color.clear
                    .frame(height: floatingTabBarInset)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxHeight: .infinity)
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.interactively)
    }

    private var backgroundView: some View {
        Image("country-list")
            .resizable()
            .aspectRatio(contentMode: .fill)
    }

    @ViewBuilder
    private func row(for country: Country) -> some View {
        switch mode {
        case .discovery:
            CountryQuickActionRow(country: country) {
                isSearchFocused = false
                selectedCountry = country
            }
        case let .picker(kind, selectedIds, otherSelectedIds, onSelect):
            PlanningSelectableCountryRow(
                country: country,
                kind: kind,
                isInTargetList: selectedIds.contains(country.id),
                isInOtherList: otherSelectedIds.contains(country.id),
                onTap: {
                    onSelect(country)
                }
            )
        }
    }

}

private struct LocalFloatingSearchBar: View {

    @Binding var text: String
    var isFocused: FocusState<Bool>.Binding

    var body: some View {

        HStack(spacing: 10) {

            Image(systemName: "magnifyingglass")
                .foregroundColor(.black)

            TextField(
                "",
                text: $text,
                prompt: Text("discovery.country_list.search_placeholder")
                    .foregroundStyle(Theme.ink.opacity(0.58))
            )
                .focused(isFocused)
                .textFieldStyle(.plain)
                .foregroundStyle(.black)
                .tint(.black)
                .submitLabel(.search)
                .textInputAutocapitalization(.never)
                .disableAutocorrection(true)
                .frame(maxWidth: .infinity)
                .frame(height: 28)

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Theme.ink)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("common.clear"))
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 48)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(red: 0.94, green: 0.92, blue: 0.86))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.black.opacity(0.05), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.05), radius: 3, y: 1)
    }
}

/// Fixed score column keeps country identities aligned even when a score is
/// unavailable. It is intentionally separate from the country name.
private struct CountryRowScore: View {
    let score: Int?
    @ScaledMetric(relativeTo: .caption) private var columnWidth: CGFloat = 42

    var body: some View {
        Group {
            if let score {
                ScorePill(score: score, compact: true)
                    .fixedSize()
            } else {
                Text("—")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.ink.opacity(0.45))
                    .accessibilityHidden(true)
            }
        }
        .frame(width: columnWidth)
    }
}

/// Distinct buttons: the country always opens details; list controls never
/// navigate. The same row works for discovery and the two saved lists.
struct CountryQuickActionRow: View {
    let country: Country
    let onTap: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onTap) {
                HStack(alignment: .center, spacing: 7) {
                    CountryRowScore(score: country.score)
                    Text(country.flagEmoji)
                        .font(.system(size: 25))
                        .frame(width: 29)
                        .accessibilityHidden(true)
                    Text(country.localizedDisplayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .layoutPriority(1)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("country.detail.\(country.id)")

            CountryMembershipButton(country: country, kind: .bucket)
            CountryMembershipButton(country: country, kind: .visited)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .background {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Theme.controlPaper.opacity(0.96))
                .overlay {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Theme.ink.opacity(0.07), lineWidth: 1)
                }
        }
    }
}

private struct PlanningSelectableCountryRow: View {
    let country: Country
    let kind: PlanningListKind
    let isInTargetList: Bool
    let isInOtherList: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 9) {
                CountryRowScore(score: country.score)
                Text(country.flagEmoji)
                    .font(.system(size: 22))
                    .frame(width: 28, alignment: .leading)

                VStack(alignment: .leading, spacing: 6) {
                    Text(country.localizedDisplayName)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.black)
                        .fixedSize(horizontal: false, vertical: true)

                    if isInOtherList {
                        Text(kind.otherListLabel)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.black.opacity(0.72))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                Capsule()
                                    .fill(Color.black.opacity(0.08))
                            )
                    }
                }

                Spacer(minLength: 4)

                Image(systemName: isInTargetList ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(isInTargetList ? kind.membershipInk : Theme.ink.opacity(0.42))
                    .frame(width: 32, height: 44)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(isInTargetList ? kind.membershipPaper : Theme.controlPaper)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .stroke(isInTargetList ? kind.membershipInk.opacity(0.25) : Theme.ink.opacity(0.08), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isInTargetList ? .isSelected : [])
        .accessibilityIdentifier("country.picker.\(country.id)")
        .frame(maxWidth: .infinity)
        .frame(minHeight: 58)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}
