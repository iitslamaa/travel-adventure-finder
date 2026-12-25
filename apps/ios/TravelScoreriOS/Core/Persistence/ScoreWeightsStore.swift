//
//  ScoreWeightsStore.swift
//  TravelScoreriOS
//
//  Created by Lama Yassine on 2/22/26.
//

import Foundation
import Combine
import Supabase

final class ScoreWeightsStore: ObservableObject {

    private struct StoredPreferences: Codable {
        let weights: ScoreWeights
        let selectedMonth: Int
        let excludeVisitedCountries: Bool
    }

    private struct RemotePreferencesRow: Decodable {
        let advisory: Double?
        let seasonality: Double?
        let visa: Double?
        let affordability: Double?
        let language: Double?
        let selected_month: Int?
        let exclude_visited_countries: Bool?


    }

    private struct RemotePreferencesUpsert: Encodable {
        let user_id: UUID
        let advisory: Double
        let seasonality: Double
        let visa: Double
        let affordability: Double
        let language: Double
        let selected_month: Int
        let exclude_visited_countries: Bool
        let updated_at: String
    }

    @Published var weights: ScoreWeights {
        didSet {
            save()
        }
    }

    @Published var selectedMonth: Int {
        didSet {
            let clamped = Self.clampMonth(selectedMonth)
            if clamped != selectedMonth {
                selectedMonth = clamped
                return
            }
            save()
        }
    }

    @Published var excludeVisitedCountries: Bool {
        didSet {
            save()
        }
    }

    private var accountID: UUID?
    private var key: String { "score_preferences." + (accountID?.uuidString ?? "guest") }
    private var isChangingAccount = false
    private var localRevision = 0
    private var personalizationRevision = 0

    struct Personalization: Equatable {
        var language: [String: Int] = [:]
        var visas: [String: Country] = [:]
        var passports: [String] = []
    }
    @Published private(set) var personalization = Personalization()
    private var personalizationTask: Task<Void, Never>?
    private var lastPersonalizationRefresh: Date?

    func configureAccount(_ id: UUID?) {
        guard accountID != id else { return }
        personalizationTask?.cancel()
        personalizationTask = nil
        personalizationRevision += 1
        lastPersonalizationRefresh = nil
        personalization = Personalization()
        accountID = id
        isChangingAccount = true
        defer { isChangingAccount = false }
        let stored = UserDefaults.standard.data(forKey: key).flatMap {
            try? JSONDecoder().decode(StoredPreferences.self, from: $0)
        }
        weights = stored?.weights ?? .default
        selectedMonth = Self.clampMonth(stored?.selectedMonth ?? Calendar.current.component(.month, from: Date()))
        excludeVisitedCountries = stored?.excludeVisitedCountries ?? false
    }

    func scoredCountry(_ country: Country, weights override: ScoreWeights? = nil, selectedMonth month: Int? = nil) -> Country {
        var result = country.applyingLanguageScore(personalization.language[country.id])
        if !personalization.passports.isEmpty {
            if let visa = personalization.visas[country.id] {
                result = result.applyingVisa(from: visa)
            } else if !personalization.passports.contains(country.visaPassportCode?.uppercased() ?? "US") {
                result = result.removingVisa()
            }
        }
        return result.applyingOverallScore(using: override ?? weights, selectedMonth: month ?? selectedMonth)
    }

    func invalidatePersonalization() async {
        personalizationRevision += 1
        personalizationTask?.cancel()
        personalizationTask = nil
        lastPersonalizationRefresh = nil
        await refreshPersonalization(minInterval: 0)
    }

    func refreshPersonalization(minInterval: TimeInterval = 30) async {
        guard let id = accountID, SupabaseManager.shared.currentUserId == id else { return }
        if let task = personalizationTask { await task.value; return }
        if let last = lastPersonalizationRefresh, Date().timeIntervalSince(last) < minInterval { return }
        let revision = personalizationRevision
        let task = Task {
            let service = ProfileService(supabase: SupabaseManager.shared)
            async let profile = try? service.fetchMyProfile(userId: id, useCache: false)
            async let passport = try? service.fetchPassportPreferences(userId: id)
            let (fetchedProfile, fetchedPassport) = await (profile, passport)
            guard !Task.isCancelled, accountID == id, SupabaseManager.shared.currentUserId == id, revision == personalizationRevision else { return }
            var next = personalization
            if let person = fetchedProfile ?? service.cachedProfile(userId: id) {
                if person.languages.isEmpty {
                    next.language = [:]
                } else if let catalog = await CountryLanguageScoreCatalog.shared.load() {
                    next.language = catalog.compactMapValues { CountryLanguageScoreCatalog.score(person.languages, coverage: $0) }
                }
            }
            if let preferences = fetchedPassport ?? service.cachedPassportPreferences(userId: id) {
                next.passports = preferences.nationalityCountryCodes.map { $0.uppercased() }
                if let code = preferences.effectivePassportCountryCode, !next.passports.contains(code.uppercased()) {
                    next.passports.append(code.uppercased())
                }
                if next.passports.isEmpty {
                    next.visas = [:]
                } else {
                    let raw = CountryAPI.loadCachedCountries() ?? []
                    let base = raw.isEmpty ? (await CountryAPI.refreshCountriesIfNeeded() ?? []) : raw
                    let hydrated = await VisaRequirementsStore.shared.hydrate(countries: base, passportCountryCodes: next.passports)
                    next.visas = Dictionary(hydrated.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                }
            }
            guard !Task.isCancelled, accountID == id, SupabaseManager.shared.currentUserId == id, revision == personalizationRevision else { return }
            if next != personalization { personalization = next }
            if fetchedProfile != nil && fetchedPassport != nil { lastPersonalizationRefresh = Date() }
        }
        personalizationTask = task
        await task.value
        if personalizationTask == task { personalizationTask = nil }
    }
    
    init() {
        let currentMonth = Self.clampMonth(Calendar.current.component(.month, from: Date()))

        if let data = UserDefaults.standard.data(forKey: "score_preferences.guest"),
           let decoded = try? JSONDecoder().decode(StoredPreferences.self, from: data) {
            self.weights = decoded.weights
            self.selectedMonth = Self.clampMonth(decoded.selectedMonth)
            self.excludeVisitedCountries = decoded.excludeVisitedCountries
        } else {
            self.weights = .default
            self.selectedMonth = currentMonth
            self.excludeVisitedCountries = false
        }
    }
    
    func resetToDefault() {
        weights = .default
        excludeVisitedCountries = false
    }

    func applyPreset(_ preset: WeightPreset) {
        weights = preset.weights
    }

    func updatePreferences(weights: ScoreWeights, selectedMonth: Int, excludeVisitedCountries: Bool) {
        self.weights = weights
        self.selectedMonth = Self.clampMonth(selectedMonth)
        self.excludeVisitedCountries = excludeVisitedCountries
    }

    func hydrateFromSupabase(userId: UUID, supabase: SupabaseManager) async {
        guard accountID == userId, supabase.currentUserId == userId else { return }
        let revision = localRevision
        do {
            let response: PostgrestResponse<[RemotePreferencesRow]> = try await supabase.client
                .from("user_score_preferences")
                .select("advisory, seasonality, visa, affordability, language, selected_month, exclude_visited_countries")
                .eq("user_id", value: userId.uuidString)
                .limit(1)
                .execute()

            guard accountID == userId, supabase.currentUserId == userId,
                  revision == localRevision, !Task.isCancelled,
                  let row = response.value.first else { return }

            let mergedWeights = ScoreWeights(
                affordability: row.affordability ?? weights.affordability,
                visa: row.visa ?? weights.visa,
                advisory: row.advisory ?? weights.advisory,
                seasonality: row.seasonality ?? weights.seasonality,
                language: row.language ?? weights.language
            )
            let mergedSelectedMonth = Self.clampMonth(row.selected_month ?? selectedMonth)
            let mergedExcludeVisitedCountries = row.exclude_visited_countries ?? excludeVisitedCountries

            updatePreferences(
                weights: mergedWeights,
                selectedMonth: mergedSelectedMonth,
                excludeVisitedCountries: mergedExcludeVisitedCountries
            )


        } catch {
            SocialFeedDebug.log("score_preferences.remote.hydrate.error user=\(userId.uuidString) error=\(SocialFeedDebug.describe(error))")
        }
    }

    func savePreferencesToSupabase(userId: UUID, supabase: SupabaseManager) async throws {
        guard accountID == userId, supabase.currentUserId == userId else { throw CancellationError() }
        let payload = RemotePreferencesUpsert(
            user_id: userId,
            advisory: weights.advisory,
            seasonality: weights.seasonality,
            visa: weights.visa,
            affordability: weights.affordability,
            language: weights.language,
            selected_month: Self.clampMonth(selectedMonth),
            exclude_visited_countries: excludeVisitedCountries,
            updated_at: ISO8601DateFormatter().string(from: Date())
        )

        try await supabase.client
            .from("user_score_preferences")
            .upsert(payload)
            .execute()
    }
    
    private func save() {
        guard !isChangingAccount else { return }
        localRevision += 1
        let payload = StoredPreferences(
            weights: weights,
            selectedMonth: Self.clampMonth(selectedMonth),
            excludeVisitedCountries: excludeVisitedCountries
        )

        if let data = try? JSONEncoder().encode(payload) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    private static func clampMonth(_ month: Int) -> Int {
        min(max(month, 1), 12)
    }
}

extension ScoreWeightsStore {

    var totalWeight: Double {
        weights.advisory +
        weights.visa +
        weights.affordability +
        weights.seasonality +
        weights.language
    }

    func percentage(for keyPath: KeyPath<ScoreWeights, Double>) -> Int {
        let total = totalWeight
        guard total > 0 else { return 0 }
        let value = weights[keyPath: keyPath]
        return Int(((value / total) * 100).rounded())
    }

    var advisoryPercentage: Int {
        percentage(for: \.advisory)
    }

    var visaPercentage: Int {
        percentage(for: \.visa)
    }

    var affordabilityPercentage: Int {
        percentage(for: \.affordability)
    }

    var seasonalityPercentage: Int {
        percentage(for: \.seasonality)
    }

    var languagePercentage: Int {
        percentage(for: \.language)
    }

    var selectedMonthShortName: String {
        let names = ["Jan","Feb","Mar","Apr","May","Jun","Jul","Aug","Sep","Oct","Nov","Dec"]
        let month = Self.clampMonth(selectedMonth)
        return names[month - 1]
    }
}


// Country language coverage is public; only the resulting scores are account-scoped.
@MainActor
final class CountryLanguageScoreCatalog {
    static let shared = CountryLanguageScoreCatalog()
    private struct Row: Decodable {
        let country_iso2: String
        let languages: [CountryLanguageCoverage]
    }
    private var cache: [String: [CountryLanguageCoverage]] = [:]
    private var refreshedAt: Date?
    private var inFlight: Task<[String: [CountryLanguageCoverage]]?, Never>?

    func load() async -> [String: [CountryLanguageCoverage]]? {
        if let refreshedAt, Date().timeIntervalSince(refreshedAt) < 300 { return cache }
        if let inFlight { return await inFlight.value ?? (cache.isEmpty ? nil : cache) }
        let task = Task { () -> [String: [CountryLanguageCoverage]]? in
            do {
                let response: PostgrestResponse<[Row]> = try await SupabaseManager.shared.client
                    .from("country_language_profiles").select("country_iso2,languages").execute()
                guard !response.value.isEmpty else { return nil }
                return Dictionary(response.value.map { ($0.country_iso2.uppercased(), $0.languages) }, uniquingKeysWith: { first, _ in first })
            } catch { return nil }
        }
        inFlight = task
        if let fresh = await task.value {
            cache = fresh
            refreshedAt = Date()
        }
        inFlight = nil
        return cache.isEmpty ? nil : cache
    }

    static func score(_ languages: [Profile.LanguageJSON], coverage: [CountryLanguageCoverage], group: Bool = false) -> Int? {
        guard !languages.isEmpty, !coverage.isEmpty else { return nil }
        let normalized = languages.map {
            (LanguageRepository.shared.compatibilityLanguageCodes(for: $0.code), LanguageProficiency(storageValue: $0.proficiency).compatibilityMultiplier)
        }
        var best = 0.0
        for entry in coverage {
            let codes = LanguageRepository.shared.compatibilityLanguageCodes(for: entry.code)
            for (spoken, multiplier) in normalized where !spoken.isDisjoint(with: codes) {
                if group { return 100 }
                best = max(best, multiplier * entry.coverage)
            }
        }
        return best >= 0.65 ? 100 : (best >= 0.30 ? 50 : 0)
    }
}


extension Notification.Name {
    static let scorePersonalizationChanged = Notification.Name("travelaf.scorePersonalizationChanged")
}
