//
//  DiscoveryView.swift
//  TravelScoreriOS
//
//  Created by Lama Yassine on 2/9/26.
//

import SwiftUI

private enum DiscoveryDebugLog {
    static func message(_ text: @autoclosure () -> String) {
        #if DEBUG
        guard ProcessInfo.processInfo.arguments.contains("-TravelAFVerbosePerformanceLogging") else { return }
        print("[Discovery] \(text())")
        #endif
    }
}

struct DiscoveryCountryListView: View {

    @EnvironmentObject private var traveledStore: TraveledStore
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var weightsStore: ScoreWeightsStore

    @State private var searchText = ""
    @FocusState private var isSearchFocused: Bool
    @State private var sort: CountrySort = .name
    @State private var sortOrder: SortOrder = .ascending
    @State private var baseCountries: [Country] = CountryAPI.loadCachedCountries() ?? []

    private var countries: [Country] {
        // Searching updates this parent; don't recalculate all country scores
        // for each keypress. CountryListView rebuilds its weighted index only
        // when the inputs actually change.
        if weightsStore.excludeVisitedCountries {
            return baseCountries.filter { !traveledStore.ids.contains($0.id) }
        }
        return baseCountries
    }

    @MainActor
    private func reloadCountries() async {
        if baseCountries.isEmpty, let cached = CountryAPI.loadCachedCountries() {
            baseCountries = cached
        }
        if let fresh = await CountryAPI.refreshCountriesIfNeeded(minInterval: 0),
           !fresh.isEmpty, fresh != baseCountries {
            baseCountries = fresh
        }
    }

    var body: some View {
        VStack(spacing: 2) {
            HStack(spacing: 12) {
                Button {
                    dismiss()
                } label: {
                    ZStack {
                        Theme.chromeIconButtonBackground(size: 44)
                        Image(systemName: "chevron.left")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.black)
                    }
                }
                .buttonStyle(.plain)

                DiscoveryControlsView(
                    sort: $sort,
                    sortOrder: $sortOrder
                )
                .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)

            CountryListView(
                showsSearchBar: true,
                searchText: $searchText,
                countries: countries,
                appliesWeighting: true,
                sort: $sort,
                sortOrder: $sortOrder
            )
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(
            Theme.pageBackground("travel1")
                .ignoresSafeArea()
        )
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .pageRefresh { await reloadCountries() }
        .onDisappear {
            isSearchFocused = false
        }
    }
}

struct DiscoveryView: View {

    @EnvironmentObject private var weightsStore: ScoreWeightsStore
    @EnvironmentObject private var sessionManager: SessionManager
    @EnvironmentObject private var traveledStore: TraveledStore
    @Environment(\.floatingTabBarInset) private var floatingTabBarInset
    @State private var showingWeights = false
    @State private var baseCountries: [Country] = CountryAPI.loadCachedCountries() ?? []

    private var countries: [Country] {
        let filteredCountries: [Country]
        if weightsStore.excludeVisitedCountries {
            filteredCountries = baseCountries.filter { !traveledStore.ids.contains($0.id) }
        } else {
            filteredCountries = baseCountries
        }

        return filteredCountries.map {
            $0.applyingOverallScore(
                using: weightsStore.weights,
                selectedMonth: weightsStore.selectedMonth
            )
        }
    }

    var body: some View {
        ZStack {
            Theme.pageBackground("travel1")
                .ignoresSafeArea()

            VStack(spacing: 0) {
                Theme.titleBanner(String(localized: "discovery.title"))
                ScrollView {
                    VStack(spacing: 24) {
                        VStack(spacing: 24) {

                            NavigationLink {
                                DiscoveryCountryListView()
                            } label: {
                                Theme.featureCard(
                                    icon: "globe.americas",
                                    title: String(localized: "discovery.countries.title"),
                                    subtitle: String(localized: "discovery.countries.subtitle")
                                ) {
                                    Image(systemName: "chevron.right")
                                        .foregroundColor(.black)
                                }
                            }
                            .buttonStyle(.plain)

                            NavigationLink {
                                WhenToGoView(
                                    countries: baseCountries,
                                    weightsStore: weightsStore,
                                    traveledStore: traveledStore
                                )
                            } label: {
                                Theme.featureCard(
                                    icon: "calendar",
                                    title: String(localized: "discovery.when_to_go.title"),
                                    subtitle: String(localized: "discovery.when_to_go.subtitle")
                                ) {
                                    Image(systemName: "chevron.right")
                                        .foregroundColor(.black)
                                }
                            }
                            .buttonStyle(.plain)

                            NavigationLink {
                                DiscoveryMapView(countries: countries)
                            } label: {
                                Theme.featureCard(
                                    icon: "map.fill",
                                    title: String(localized: "discovery.map.title"),
                                    subtitle: String(localized: "discovery.map.subtitle")
                                ) {
                                    Image(systemName: "chevron.right")
                                        .foregroundColor(.black)
                                }
                            }
                            .buttonStyle(.plain)

                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 18)

                        Spacer(minLength: 20)
                    }
                    .frame(maxWidth: .infinity)
                    .background(.clear)
                    .padding(.horizontal, Theme.pageHorizontalInset)
                    .padding(.bottom, floatingTabBarInset + 12)
                }
                .scrollIndicators(.hidden)
            }

            VStack {
                HStack {
                    Button {
                        showingWeights = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(Theme.ink)
                            .frame(width: 44, height: 44)
                            .background(Theme.chromeIconButtonBackground(size: 44))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("common.edit"))

                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)

                Spacer()
            }
        }
        .background(Color.clear)
        .ignoresSafeArea(edges: .bottom)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .navigationBar)
        .pageRefresh {
            if baseCountries.isEmpty, let cached = CountryAPI.loadCachedCountries() {
                baseCountries = cached
            }
            if let fresh = await CountryAPI.refreshCountriesIfNeeded(minInterval: 0),
               !fresh.isEmpty, fresh != baseCountries {
                baseCountries = fresh
            }
        }
        .sheet(isPresented: $showingWeights) {
            NavigationStack {
                CustomWeightsView(
                    userId: sessionManager.userId,
                    initialWeights: weightsStore.weights,
                    initialSelectedMonth: weightsStore.selectedMonth,
                    initialExcludeVisitedCountries: weightsStore.excludeVisitedCountries
                )
                    .environmentObject(weightsStore)
            }
        }
    }

    struct DiscoverySquareCard: View {

        let title: String
        let subtitle: String
        let icon: String

        var body: some View {
            ZStack {

                VStack(spacing: 0) {

                    VStack {
                        ZStack {
                            Circle()
                                .fill(Theme.accent.opacity(0.15))
                                .frame(width: 48, height: 48)

                            Image(systemName: icon)
                                .font(.system(size: 22, weight: .semibold))
                                .foregroundStyle(Theme.accent)
                        }
                    }
                    .padding(.top, 18)

                    VStack(spacing: 4) {
                        Text(title)
                            .font(.headline)

                        Text(subtitle)
                            .font(.caption)
                            .foregroundColor(.black)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, Theme.spacingMedium)
                    .padding(.vertical, 8)

                }
                .frame(maxWidth: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color(red: 0.97, green: 0.95, blue: 0.90))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.black.opacity(0.05), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.12), radius: 10, y: 6)
            }
        }
    }

    struct DiscoveryWideCard: View {

        let title: String
        let subtitle: String
        let icon: String

        var body: some View {
            ZStack {

                VStack(spacing: 0) {

                    HStack(spacing: 14) {
                        ZStack {
                            Circle()
                                .fill(Theme.accent.opacity(0.15))
                                .frame(width: 48, height: 48)

                            Image(systemName: icon)
                                .font(.system(size: 22, weight: .semibold))
                                .foregroundStyle(Theme.accent)
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            Text(title)
                                .font(.headline)

                            Text(subtitle)
                                .font(.caption)
                                .foregroundColor(.black)
                        }

                        Spacer()

                        Image(systemName: "chevron.right")
                            .foregroundColor(.black)
                    }
                    .padding(Theme.spacingMedium)

                }
                .frame(maxWidth: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color(red: 0.97, green: 0.95, blue: 0.90))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.black.opacity(0.05), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.12), radius: 10, y: 6)
            }
        }
    }

    struct FloatingSearchBar: View {
        @Binding var text: String
        var isFocused: FocusState<Bool>.Binding

        var body: some View {
            VStack {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .foregroundColor(.black)

                    TextField("discovery.search_countries_and_territories", text: $text)
                        .focused(isFocused)
                        .submitLabel(.search)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .onSubmit { isFocused.wrappedValue = false }

                    if isFocused.wrappedValue && !text.isEmpty {
                        Button {
                            text = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.black)
                        }
                        .buttonStyle(.plain)
                    }

                    if isFocused.wrappedValue {
                        Button {
                            isFocused.wrappedValue = false
                        } label: {
                            Image(systemName: "chevron.down")
                                .foregroundColor(.black)
                                .font(.system(size: 16, weight: .semibold))
                        }
                    }
                }
                .padding(Theme.spacingSmall)
                .background(
                    Theme.cardBackground(corner: 14)
                )
                .padding(.horizontal)
                .padding(.bottom, 8)
            }
            .padding(.top, 10)
            .background(.ultraThinMaterial)
            .shadow(radius: 8)
            .padding(.top, 0)
        }
    }

    #Preview {
        DiscoveryCountryListView()
    }
}
