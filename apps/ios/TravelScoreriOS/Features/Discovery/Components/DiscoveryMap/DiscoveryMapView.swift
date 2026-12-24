//
//  DiscoveryMapView.swift
//  TravelScoreriOS
//

import SwiftUI

struct DiscoveryMapView: View {
    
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
    @State private var isVisible: Bool = false
    
    var body: some View {
        ZStack(alignment: .bottom) {
            
            if shouldMountMap {
                DiscoveryMapRepresentable(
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
                .padding(.horizontal, 16)
                .padding(.bottom, floatingTabBarInset + 10)
                .zIndex(2)
                .transition(.move(edge: .bottom))
                .animation(.easeInOut, value: selectedCountryISO)
            }
        }
        .onAppear {
            isVisible = true
            selectedCountryISO = nil
            isLoadingMap = true
            shouldMountMap = false

            DispatchQueue.main.async {
                guard isVisible else { return }
                shouldMountMap = true
            }
        }
        .onDisappear {
            isVisible = false
            selectedCountryISO = nil
            isLoadingMap = true
            shouldMountMap = false
        }
        .pageRefresh(showsButton: true) {
            if let fresh = await CountryAPI.refreshCountriesIfNeeded(minInterval: 0), !fresh.isEmpty {
                freshCountries = fresh
            }
        }
        .preferredColorScheme(nil)
    }
    
    private func matchedCountry(for iso: String) -> Country? {
        let normalizedISO = iso.uppercased()
        return displayedCountries.first { $0.iso2.uppercased() == normalizedISO }
            ?? displayedCountries.first { $0.name == iso }
    }
}
