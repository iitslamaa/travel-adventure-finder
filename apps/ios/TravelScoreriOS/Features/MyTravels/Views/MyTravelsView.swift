//
//  MyTravelsView.swift
//  TravelScoreriOS
//

import SwiftUI

struct MyTravelsView: View {
    @EnvironmentObject private var sessionManager: SessionManager
    @EnvironmentObject private var weightsStore: ScoreWeightsStore
    @EnvironmentObject private var traveledStore: TraveledStore
    @EnvironmentObject private var profileVM: ProfileViewModel
    @EnvironmentObject private var bucketListStore: BucketListStore
    @State private var countries: [Country] = []
    @State private var traveledCountryIds: Set<String> = []
    @State private var isLoading: Bool = true
    @State private var hasLoadedOnce: Bool = false
    @State private var showingAddCountries = false
    @State private var selectedCountry: Country?
    @State private var searchText = ""

    private var visitedCountries: [Country] {
        countries
            .filter { traveledCountryIds.contains($0.id) }
            .sorted { $0.localizedDisplayName.localizedCaseInsensitiveCompare($1.localizedDisplayName) == .orderedAscending }
    }

    var body: some View {
        ZStack {
            Theme.pageBackground("travel2")
                .ignoresSafeArea()

            VStack(spacing: 12) {
                SavedCountryListHeader(kind: .visited, count: RestrictedTerritoryCatalog.regularIDs(traveledCountryIds).count) {
                    showingAddCountries = true
                }

                if isLoading {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if visitedCountries.isEmpty {
                    ScrollView {
                        ContentUnavailableView(
                            PlanningListKind.visited.emptyTitle,
                            systemImage: PlanningListKind.visited.emptySystemImage,
                            description: Text(PlanningListKind.visited.emptyDescription)
                        )
                        .frame(maxWidth: .infinity, minHeight: 200)
                        .background(Theme.listCardBackground())
                        .padding(.horizontal, Theme.pageHorizontalInset)
                    }
                    .floatingDockViewport()
                } else {
                    VStack(spacing: 10) {
                        if visitedCountries.count > 5 || !searchText.isEmpty {
                            SavedCountrySearchField(text: $searchText)
                                .padding(.horizontal, Theme.pageHorizontalInset)
                        }
                        ScrollView {
                            LazyVStack(spacing: 10) {
                                ForEach(visitedCountries.filter { country in
                                    searchText.isEmpty || country.localizedSearchableNames.contains {
                                        $0.normalizedSearchKey.contains(searchText.normalizedSearchKey)
                                    }
                                }) { country in
                                    CountryQuickActionRow(country: weightsStore.scoredCountry(country)) {
                                        selectedCountry = country
                                    }
                                }
                                if !searchText.isEmpty && !visitedCountries.contains(where: { country in
                                    country.localizedSearchableNames.contains { $0.normalizedSearchKey.contains(searchText.normalizedSearchKey) }
                                }) {
                                    ContentUnavailableView.search(text: searchText)
                                        .background(Theme.listCardBackground())
                                }
                            }
                            .padding(.horizontal, Theme.pageHorizontalInset)
                            .padding(.bottom, 16)
                        }
                        .floatingDockViewport()
                        .scrollIndicators(.hidden)
                        .scrollDismissesKeyboard(.interactively)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .navigationTitle(PlanningListKind.visited.title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $selectedCountry) { country in
            CountryDetailView(country: country)
        }
        .sheet(isPresented: $showingAddCountries) {
            NavigationStack {
                PlanningCountryPickerView(
                    kind: .visited,
                    countries: countries.isEmpty ? (CountryAPI.loadCachedCountries() ?? []) : countries,
                    selectedIds: traveledCountryIds,
                    otherSelectedIds: bucketListStore.ids,
                    onSave: { additions, removals in
                        await saveCountries(additions: additions, removals: removals)
                    }
                )
            }
            .presentationDragIndicator(.visible)
        }
        .pageRefresh(scope: sessionManager.userId?.uuidString ?? "guest") {
            await loadVisitedListIfNeeded()
            await weightsStore.refreshPersonalization()
        }
        .onReceive(traveledStore.$ids) { ids in
            traveledCountryIds = ids
        }
    }

    @MainActor
    private func loadVisitedListIfNeeded() async {
        if countries.isEmpty,
           let cached = CountryAPI.loadCachedCountries(),
           !cached.isEmpty {
            countries = cached
        }

        if traveledCountryIds.isEmpty || !hasLoadedOnce {
            traveledCountryIds = traveledStore.ids
        }

        let shouldShowBlockingLoad = !hasLoadedOnce && countries.isEmpty && traveledCountryIds.isEmpty
        isLoading = shouldShowBlockingLoad
        hasLoadedOnce = true

        let userId = sessionManager.userId
        let initialIds = traveledCountryIds
        let service = ProfileService(supabase: SupabaseManager.shared)
        async let freshCountriesTask = CountryAPI.refreshCountriesIfNeeded(minInterval: 0)
        async let traveledFetchTask: Set<String>? = {
            guard let userId else { return nil }
            return try? await service.fetchTraveledCountries(userId: userId)
        }()

        if let traveled = await traveledFetchTask,
           sessionManager.userId == userId, traveledCountryIds == initialIds, !Task.isCancelled {
            traveledCountryIds = traveled
            traveledStore.replace(with: traveled)
        }

        if let fresh = await freshCountriesTask, !fresh.isEmpty {
            countries = fresh
        }

        isLoading = false
    }

    @MainActor
    private func saveCountries(additions: Set<String>, removals: Set<String>) async -> Bool {
        let targetUser = sessionManager.userId
        let changes = additions.union(removals).sorted()
        var allSucceeded = true
        var added: [String] = []
        for countryId in changes {
            guard sessionManager.userId == targetUser else { return false }
            let desired = additions.contains(countryId)
            guard traveledStore.ids.contains(countryId) != desired else { continue }
            let succeeded = await profileVM.setCountryMembership(
                countryId, kind: .visited, isSelected: desired,
                session: sessionManager, bucket: bucketListStore, traveled: traveledStore,
                recordActivity: false
            )
            allSucceeded = allSucceeded && succeeded
            if succeeded && desired { added.append(countryId) }
        }
        if let targetUser, sessionManager.userId == targetUser, !added.isEmpty {
            try? await SocialActivityService().recordCountryListActivity(
                actorUserId: targetUser, eventType: .countryVisited, countryIds: added
            )
        }
        return allSucceeded
    }

}

#Preview {
    NavigationStack {
        MyTravelsView()
    }
}
