//
//  BucketListView.swift
//  TravelScoreriOS
//

import SwiftUI

struct BucketListView: View {
    @EnvironmentObject private var sessionManager: SessionManager
    @EnvironmentObject private var weightsStore: ScoreWeightsStore
    @EnvironmentObject private var bucketListStore: BucketListStore
    @EnvironmentObject private var profileVM: ProfileViewModel
    @EnvironmentObject private var traveledStore: TraveledStore
    @State private var countries: [Country] = []
    @State private var bucketCountryIds: Set<String> = []
    @State private var isLoading: Bool = true
    @State private var hasLoadedOnce: Bool = false
    @State private var showingAddCountries = false
    @State private var selectedCountry: Country?
    @State private var searchText = ""

    private var bucketedCountries: [Country] {
        countries
            .filter { bucketCountryIds.contains($0.id) }
            .sorted { $0.localizedDisplayName.localizedCaseInsensitiveCompare($1.localizedDisplayName) == .orderedAscending }
    }

    var body: some View {
        ZStack {
            Theme.pageBackground("travel2")
                .ignoresSafeArea()

            VStack(spacing: 12) {
                SavedCountryListHeader(kind: .bucket, count: RestrictedTerritoryCatalog.regularIDs(bucketCountryIds).count) {
                    showingAddCountries = true
                }

                if isLoading {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if bucketedCountries.isEmpty {
                    ScrollView {
                        ContentUnavailableView(
                            PlanningListKind.bucket.emptyTitle,
                            systemImage: PlanningListKind.bucket.emptySystemImage,
                            description: Text(PlanningListKind.bucket.emptyDescription)
                        )
                        .frame(maxWidth: .infinity, minHeight: 200)
                        .background(Theme.listCardBackground())
                        .padding(.horizontal, Theme.pageHorizontalInset)
                    }
                    .floatingDockViewport()
                } else {
                    VStack(spacing: 10) {
                        if bucketedCountries.count > 5 || !searchText.isEmpty {
                            SavedCountrySearchField(text: $searchText)
                                .padding(.horizontal, Theme.pageHorizontalInset)
                        }
                        ScrollView {
                            LazyVStack(spacing: 10) {
                                ForEach(bucketedCountries.filter { country in
                                    searchText.isEmpty || country.localizedSearchableNames.contains {
                                        $0.normalizedSearchKey.contains(searchText.normalizedSearchKey)
                                    }
                                }) { country in
                                    CountryQuickActionRow(country: weightsStore.scoredCountry(country)) {
                                        selectedCountry = country
                                    }
                                }
                                if !searchText.isEmpty && !bucketedCountries.contains(where: { country in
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
        .navigationTitle(PlanningListKind.bucket.title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $selectedCountry) { country in
            CountryDetailView(country: country)
        }
        .sheet(isPresented: $showingAddCountries) {
            NavigationStack {
                PlanningCountryPickerView(
                    kind: .bucket,
                    countries: countries.isEmpty ? (CountryAPI.loadCachedCountries() ?? []) : countries,
                    selectedIds: bucketCountryIds,
                    otherSelectedIds: traveledStore.ids,
                    onSave: { additions, removals in
                        await saveCountries(additions: additions, removals: removals)
                    }
                )
            }
            .presentationDragIndicator(.visible)
        }
        .pageRefresh(scope: sessionManager.userId?.uuidString ?? "guest") {
            await loadBucketListIfNeeded()
            await weightsStore.refreshPersonalization()
        }
        .onReceive(bucketListStore.$ids) { ids in
            SocialFeedDebug.log(
                "bucket.view.store_receive before_\(SocialFeedDebug.countrySetSummary(bucketCountryIds)) incoming_\(SocialFeedDebug.countrySetSummary(ids))"
            )
            bucketCountryIds = ids
        }
    }

    @MainActor
    private func loadBucketListIfNeeded() async {
        SocialFeedDebug.log(
            "bucket.view.load.start has_loaded=\(hasLoadedOnce) local_\(SocialFeedDebug.countrySetSummary(bucketCountryIds)) store_\(SocialFeedDebug.countrySetSummary(bucketListStore.ids)) user=\(sessionManager.userId?.uuidString ?? "nil")"
        )
        if countries.isEmpty,
           let cached = CountryAPI.loadCachedCountries(),
           !cached.isEmpty {
            countries = cached
            SocialFeedDebug.log("bucket.view.load.countries_cache count=\(cached.count)")
        }

        if bucketCountryIds.isEmpty || !hasLoadedOnce {
            bucketCountryIds = bucketListStore.ids
            SocialFeedDebug.log(
                "bucket.view.load.seed_from_store local_\(SocialFeedDebug.countrySetSummary(bucketCountryIds))"
            )
        }

        let shouldShowBlockingLoad = !hasLoadedOnce && countries.isEmpty && bucketCountryIds.isEmpty
        isLoading = shouldShowBlockingLoad
        hasLoadedOnce = true

        let userId = sessionManager.userId
        let initialIds = bucketCountryIds
        let service = ProfileService(supabase: SupabaseManager.shared)
        async let freshCountriesTask = CountryAPI.refreshCountriesIfNeeded(minInterval: 0)
        async let bucketFetchTask: Set<String>? = {
            guard let userId else { return nil }
            return try? await service.fetchBucketListCountries(userId: userId)
        }()

        if let bucket = await bucketFetchTask,
           sessionManager.userId == userId, bucketCountryIds == initialIds, !Task.isCancelled {
            SocialFeedDebug.log(
                "bucket.view.load.remote_bucket user=\(userId?.uuidString ?? "nil") remote_\(SocialFeedDebug.countrySetSummary(bucket)) before_local_\(SocialFeedDebug.countrySetSummary(bucketCountryIds))"
            )
            bucketCountryIds = bucket
            bucketListStore.replace(with: bucket)
        } else {
            SocialFeedDebug.log("bucket.view.load.remote_bucket.nil user=\(userId?.uuidString ?? "nil")")
        }

        if let fresh = await freshCountriesTask, !fresh.isEmpty {
            countries = fresh
            SocialFeedDebug.log("bucket.view.load.countries_fresh count=\(fresh.count)")
        }

        isLoading = false
        SocialFeedDebug.log(
            "bucket.view.load.end local_\(SocialFeedDebug.countrySetSummary(bucketCountryIds)) store_\(SocialFeedDebug.countrySetSummary(bucketListStore.ids))"
        )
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
            guard bucketListStore.ids.contains(countryId) != desired else { continue }
            let succeeded = await profileVM.setCountryMembership(
                countryId, kind: .bucket, isSelected: desired,
                session: sessionManager, bucket: bucketListStore, traveled: traveledStore,
                recordActivity: false
            )
            allSucceeded = allSucceeded && succeeded
            if succeeded && desired { added.append(countryId) }
        }
        if let targetUser, sessionManager.userId == targetUser, !added.isEmpty {
            try? await SocialActivityService().recordCountryListActivity(
                actorUserId: targetUser, eventType: .bucketListAdded, countryIds: added
            )
        }
        return allSucceeded
    }

}

#Preview {
    NavigationStack {
        BucketListView()
    }
}
