//
//  WhenToGoViewModel.swift
//  TravelScoreriOS
//
//  Created by Lama Yassine on 1/22/26.
//

import Foundation
import SwiftUI
import Combine

@MainActor
final class WhenToGoViewModel: ObservableObject {

    struct SeasonSection: Identifiable, Hashable {
        let seasonType: SeasonType
        let title: String
        let note: String
        let countries: [WhenToGoItem]

        var id: SeasonType { seasonType }
    }

    static var currentMonth: Int {
        Calendar.current.component(.month, from: Date())
    }

    @Published var selectedMonthIndex: Int = WhenToGoViewModel.currentMonth {
        didSet {
            guard oldValue != selectedMonthIndex else { return }
            if weightsStore.selectedMonth != selectedMonthIndex {
                weightsStore.selectedMonth = selectedMonthIndex
            }
            recalculateForSelectedMonth()
        }
    }

    @Published var selectedCountry: WhenToGoItem? = nil
    @Published private(set) var countriesForSelectedMonth: [WhenToGoItem] = []
    @Published private(set) var seasonSections: [SeasonSection] = []

    private let weightsStore: ScoreWeightsStore
    private let traveledStore: TraveledStore
    private var allCountries: [Country]
    private var cancellables = Set<AnyCancellable>()

    init(countries: [Country], weightsStore: ScoreWeightsStore, traveledStore: TraveledStore) {
        self.allCountries = RestrictedTerritoryCatalog.regularCountries(countries)
        self.weightsStore = weightsStore
        self.traveledStore = traveledStore

        self.selectedMonthIndex = weightsStore.selectedMonth

        weightsStore.$weights
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] weights in
                // @Published sends before assignment; use the new weights.
                self?.recalculateForSelectedMonth(using: weights)
            }
            .store(in: &cancellables)

        weightsStore.$selectedMonth
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] month in
                guard let self, self.weightsStore.selectedMonth == month,
                      self.selectedMonthIndex != month else { return }
                self.selectedMonthIndex = month
            }
            .store(in: &cancellables)

        weightsStore.$excludeVisitedCountries
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.recalculateForSelectedMonth() }
            .store(in: &cancellables)
        weightsStore.$personalization
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.recalculateForSelectedMonth() }
            .store(in: &cancellables)
        traveledStore.$ids
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.recalculateForSelectedMonth() }
            .store(in: &cancellables)

        recalculateForSelectedMonth()
    }

    var peakCount: Int { seasonSections.first(where: { $0.seasonType == .peak })?.countries.count ?? 0 }
    var goodCount: Int { seasonSections.first(where: { $0.seasonType == .good })?.countries.count ?? 0 }
    var shoulderCount: Int { seasonSections.first(where: { $0.seasonType == .shoulder })?.countries.count ?? 0 }
    var poorCount: Int { seasonSections.first(where: { $0.seasonType == .poor })?.countries.count ?? 0 }
    var totalCount: Int { countriesForSelectedMonth.count }

    func refreshCountries() async {
        if let fresh = await CountryAPI.refreshCountriesIfNeeded(minInterval: 0), !fresh.isEmpty, fresh != allCountries {
            allCountries = fresh
            recalculateForSelectedMonth()
        }
        await weightsStore.refreshPersonalization()
    }

    func recalculateForSelectedMonth(using weights: ScoreWeights? = nil) {
        let effectiveWeights = weights ?? weightsStore.weights
        let items = allCountries.compactMap { country -> WhenToGoItem? in
            guard !weightsStore.excludeVisitedCountries || !traveledStore.ids.contains(country.id) else { return nil }
            guard let seasonType = computeSeasonType(for: country),
                  let seasonalityScore = computeSeasonalityScore(for: country)
            else { return nil }

            let adjustedCountry = weightsStore.scoredCountry(country, weights: effectiveWeights, selectedMonth: selectedMonthIndex)

            return WhenToGoItem(
                country: adjustedCountry,
                seasonType: seasonType,
                seasonalityScore: seasonalityScore
            )
        }

        let sections = buildSections(from: items)
        if countriesForSelectedMonth != items { countriesForSelectedMonth = items }
        if seasonSections != sections { seasonSections = sections }
        if let selectedCountry {
            self.selectedCountry = items.first { $0.id == selectedCountry.id }
        }
    }

    private func computeSeasonType(for country: Country) -> SeasonType? {
        switch country.resolvedSeasonalityLabel(for: selectedMonthIndex) {
        case "best":
            return .peak
        case "good":
            return .good
        case "shoulder":
            return .shoulder
        case "poor":
            return .poor
        default:
            return nil
        }
    }

    private func computeSeasonalityScore(for country: Country) -> Int? {
        country.resolvedSeasonalityScore(for: selectedMonthIndex)
    }

    private func buildSections(from items: [WhenToGoItem]) -> [SeasonSection] {
        let grouped = Dictionary(grouping: items, by: \.seasonType)

        return [
            SeasonSection(
                seasonType: .peak,
                title: String(localized: "seasonality.section.peak.title"),
                note: String(localized: "seasonality.section.peak.note"),
                countries: sortedCountries(in: grouped[.peak] ?? [])
            ),
            SeasonSection(
                seasonType: .good,
                title: String(localized: "seasonality.section.good.title"),
                note: String(localized: "seasonality.section.good.note"),
                countries: sortedCountries(in: grouped[.good] ?? [])
            ),
            SeasonSection(
                seasonType: .shoulder,
                title: String(localized: "seasonality.section.shoulder.title"),
                note: String(localized: "seasonality.section.shoulder.note"),
                countries: sortedCountries(in: grouped[.shoulder] ?? [])
            ),
            SeasonSection(
                seasonType: .poor,
                title: String(localized: "seasonality.section.rough.title"),
                note: String(localized: "seasonality.section.rough.note"),
                countries: sortedCountries(in: grouped[.poor] ?? [])
            ),
        ]
        .filter { !$0.countries.isEmpty }
    }

    private func sortedCountries(in items: [WhenToGoItem]) -> [WhenToGoItem] {
        items.sorted {
            ($0.country.score ?? Int.min) > ($1.country.score ?? Int.min)
        }
    }
}
