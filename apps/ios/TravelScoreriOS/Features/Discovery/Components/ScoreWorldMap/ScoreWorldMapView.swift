//
//  ScoreWorldMapView.swift
//  TravelScoreriOS
//

import SwiftUI

struct ScoreWorldMapView: View {
    
    let countries: [Country]
    @EnvironmentObject private var weightsStore: ScoreWeightsStore
    @EnvironmentObject private var traveledStore: TraveledStore
    @Environment(\.floatingTabBarInset) private var floatingTabBarInset
    @State private var freshCountries: [Country]?
    private var displayedCountries: [Country] {
        guard let freshCountries else { return countries }
        return freshCountries
            .filter { !weightsStore.excludeVisitedCountries || !traveledStore.ids.contains($0.id) }
            .map { $0.applyingOverallScore(using: weightsStore.weights, selectedMonth: weightsStore.selectedMonth) }
    }
    
    @State private var selectedCountryISO: String? = nil
    @State private var isLoadingMap: Bool = true
    @State private var shouldMountMap: Bool = false
    
    var body: some View {
        ZStack(alignment: .bottom) {
            
            if shouldMountMap {
                ScoreWorldMapRepresentable(
                    countries: displayedCountries,
                    highlightedISOs: [],
                    selectedCountryISO: $selectedCountryISO,
                    isLoading: $isLoadingMap
                )
                .ignoresSafeArea()
                .allowsHitTesting(!isLoadingMap)
            } else {
                Color(.systemBackground)
                    .ignoresSafeArea()
            }
            
            if isLoadingMap {
                LoadingOverlayView()
                    .transition(.opacity)
                    .animation(.easeInOut(duration: 0.25), value: isLoadingMap)
            }
            
            if let iso = selectedCountryISO,
               let country = matchedCountry(for: iso) {
                
                ScoreCountryDrawerView(
                    country: country,
                    onDismiss: { selectedCountryISO = nil }
                )
                .padding(.horizontal, Theme.pageHorizontalInset)
                .padding(.bottom, floatingTabBarInset + 10)
                .transition(.move(edge: .bottom))
                .animation(.easeInOut, value: selectedCountryISO)
            }
        }
        .onAppear {
            DispatchQueue.main.async {
                shouldMountMap = true
            }
        }
        .pageRefresh(showsButton: true) {
            if let fresh = await CountryAPI.refreshCountriesIfNeeded(minInterval: 0), !fresh.isEmpty {
                freshCountries = fresh
            }
        }
        .preferredColorScheme(nil)
    }
    
    private func matchedCountry(for iso: String) -> Country? {
        displayedCountries.first { $0.iso2.uppercased() == iso.uppercased() }
        ?? displayedCountries.first { $0.name == iso }
    }
}
