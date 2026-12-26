//
//  CountryDetailView.swift
//  TravelScoreriOS
//
//  Created by Lama Yassine on 11/11/25.
//

import SwiftUI
import PostgREST
import Supabase
import Combine
import MapKit
import CryptoKit
import QuartzCore

#if canImport(Translation)
import Translation
#endif

private enum CountryDetailDebugLog {
    nonisolated static func message(_ text: @autoclosure () -> String) {
        #if DEBUG
        guard ProcessInfo.processInfo.arguments.contains("-TravelAFVerbosePerformanceLogging") else { return }
        print("[CountryDetail \(timestamp())] \(text())")
        #endif
    }

    nonisolated static func durationText(since startTime: TimeInterval) -> String {
        String(format: "%.0fms", (Date().timeIntervalSinceReferenceDate - startTime) * 1000)
    }

    nonisolated static func languageSummary(_ languages: [CountryLanguageCoverage]) -> String {
        languages
            .prefix(8)
            .map { "\($0.code):\($0.type):\(String(format: "%.2f", $0.coverage))" }
            .joined(separator: ",")
    }

    nonisolated static func profileLanguageSummary(_ languages: [Profile.LanguageJSON]) -> String {
        languages
            .prefix(8)
            .map { "\($0.code):\($0.proficiency)" }
            .joined(separator: ",")
    }

    nonisolated private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter.string(from: Date())
    }
}

private enum CountryDetailLocalized {
    nonisolated static func string(_ key: String, fallback: String) -> String {
        let localized = Bundle.main.localizedString(forKey: key, value: nil, table: nil)
        guard localized != key else {
            CountryDetailDebugLog.message("localization.missing key=\(key) fallback=\(fallback)")
            return fallback
        }

        return localized
    }

    nonisolated static func isMissing(_ key: String) -> Bool {
        Bundle.main.localizedString(forKey: key, value: nil, table: nil) == key
    }
}

struct CountryDetailView: View {
    @State var country: Country
    @EnvironmentObject private var weightsStore: ScoreWeightsStore
    @EnvironmentObject private var sessionManager: SessionManager
    @EnvironmentObject private var profileVM: ProfileViewModel
    @StateObject private var visaStore = VisaRequirementsStore.shared
    @State private var scrollAnchor: String? = nil
    @State private var countryLanguageProfile: CountryLanguageProfile?
    @State private var isResolvingVisaContext: Bool = false
    @StateObject private var engagementVM = CountryFriendEngagementViewModel()
    @State private var activeSheet: CountryDetailSheet?
    @State private var countryRefreshTask: Task<Void, Never>?
    @State private var profileWarmupTask: Task<Void, Never>?
    @State private var passportContextWarmupTask: Task<Void, Never>?
    @State private var languageProfileTask: Task<Void, Never>?
    @State private var visaPresentationTask: Task<Void, Never>?
    @State private var isPreparingContent: Bool = false
    @State private var isLoadingLanguageCompatibility: Bool = false
    @State private var isResolvingVisaPresentation: Bool = false

    private var passportFallbackCountryCode: String {
        profileVM.effectivePassportCountryCode?.nilIfBlank ?? "US"
    }

    private var shouldPromptForPassportSetup: Bool {
        sessionManager.isAuthenticated && profileVM.passportNationalities.isEmpty
    }

    private var displayedCountry: Country {
        let personalized = weightsStore.scoredCountry(country)
        guard let profile = profileVM.profile, profile.id == sessionManager.userId,
              let evidence = countryLanguageProfile, evidence.countryISO2.uppercased() == country.id else { return personalized }
        return personalized.applyingLanguageScore(CountryLanguageScoreCatalog.score(profile.languages, coverage: evidence.languages))
            .applyingOverallScore(using: weightsStore.weights, selectedMonth: weightsStore.selectedMonth)
    }

    private var shouldShowLanguageCompatibilityLoading: Bool {
        sessionManager.isAuthenticated
            && (
                (
                    profileVM.profile == nil
                    && (!profileVM.hasLoadedCoreData || profileVM.isLoading || isLoadingLanguageCompatibility)
                )
                || (isLoadingLanguageCompatibility && countryLanguageProfile == nil)
            )
    }

    private var languageCompatibility: CountryLanguageCompatibilityResult {
        guard let profile = profileVM.profile else {
            CountryDetailDebugLog.message(
                "language.compatibility.fallback reason=profile_missing iso2=\(country.iso2.uppercased()) country=\(country.localizedDisplayName) session_user=\(sessionManager.userId?.uuidString ?? "nil") profile_user=\(profileVM.userId.uuidString) authenticated=\(sessionManager.isAuthenticated) country_profile_loaded=\(countryLanguageProfile != nil) profile_languages=0 localization_headline_missing=\(CountryDetailLocalized.isMissing("country_detail.language.profile_missing.headline"))"
            )
            return CountryLanguageCompatibilityResult(
                score: 0,
                headline: CountryDetailLocalized.string(
                    "country_detail.language.profile_missing.headline",
                    fallback: "Add your languages to compare"
                ),
                detail: CountryDetailLocalized.string(
                    "country_detail.language.profile_missing.detail",
                    fallback: "Set up the languages you speak in your profile to see how easy communication may feel here."
                ),
                primaryLanguageCode: "",
                evidence: nil
            )
        }

        guard let countryLanguageProfile else {
            CountryDetailDebugLog.message(
                "language.compatibility.fallback reason=country_profile_missing iso2=\(country.iso2.uppercased()) country=\(country.localizedDisplayName) session_user=\(sessionManager.userId?.uuidString ?? "nil") profile_user=\(profileVM.userId.uuidString) authenticated=\(sessionManager.isAuthenticated) profile_languages=\(profile.languages.count) profile_language_preview=[\(CountryDetailDebugLog.profileLanguageSummary(profile.languages))] localization_headline_missing=\(CountryDetailLocalized.isMissing("country_detail.language.data_missing.headline"))"
            )
            return CountryLanguageCompatibilityResult(
                score: 0,
                headline: CountryDetailLocalized.string(
                    "country_detail.language.data_missing.headline",
                    fallback: "Language data coming soon"
                ),
                detail: CountryDetailLocalized.string(
                    "country_detail.language.data_missing.detail",
                    fallback: "We do not have language coverage data for this country yet, so this score is not included in your match."
                ),
                primaryLanguageCode: "",
                evidence: nil
            )
        }

        CountryDetailDebugLog.message(
            "language.compatibility.evaluate iso2=\(country.iso2.uppercased()) country=\(country.localizedDisplayName) profile_languages=\(profile.languages.count) profile_language_preview=[\(CountryDetailDebugLog.profileLanguageSummary(profile.languages))] country_languages=\(countryLanguageProfile.languages.count) country_language_preview=[\(CountryDetailDebugLog.languageSummary(countryLanguageProfile.languages))] source=\(countryLanguageProfile.source ?? "nil") source_version=\(countryLanguageProfile.sourceVersion ?? "nil") evidence=\(countryLanguageProfile.evidence.count)"
        )
        return CountryLanguageCompatibilityScorer.evaluate(
            userLanguages: profile.languages,
            countryProfile: countryLanguageProfile
        )
    }

    @MainActor
    private var localizedVisaPassportLabels: [String] {
        let currentPassportCodes = profileVM.passportNationalities
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }
            .filter { !$0.isEmpty }

        if let passportCode = country.visaPassportCode?.nilIfBlank,
           currentPassportCodes.isEmpty || currentPassportCodes.contains(passportCode.uppercased()) {
            return [CountrySelectionFormatter.localizedName(for: passportCode)]
        }

        if
            let rawLabel = country.visaPassportLabel?.nilIfBlank,
            rawLabel.contains(" / ")
        {
            if !currentPassportCodes.isEmpty {
                return currentPassportCodes.map(CountrySelectionFormatter.localizedName(for:))
            }

            return rawLabel
                .components(separatedBy: " / ")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }

        if let rawLabel = country.visaPassportLabel?.nilIfBlank,
           currentPassportCodes.isEmpty {
            return [rawLabel]
        }

        if let effectivePassportCode = profileVM.effectivePassportCountryCode?.nilIfBlank {
            return [CountrySelectionFormatter.localizedName(for: effectivePassportCode)]
        }

        if shouldPromptForPassportSetup {
            return [CountrySelectionFormatter.localizedName(for: passportFallbackCountryCode)]
        }

        if let activePassportLabel = visaStore.activePassportLabel?.nilIfBlank {
            return [activePassportLabel]
        }

        return []
    }

    @MainActor
    private var visaPassportLabel: String {
        if !localizedVisaPassportLabels.isEmpty {
            return localizedVisaPassportLabels.joined(separator: " / ")
        }

        if profileVM.passportNationalities.count > 1 {
            return String(localized: "trip_planner.visa.best_saved_passport")
        }

        return visaStore.activePassportLabel ?? String(localized: "trip_planner.visa.default_passport_label")
    }

    @MainActor
    private var recommendedPassportLabel: String? {
        guard profileVM.passportNationalities.count > 1 else { return nil }

        if let passportCode = country.visaPassportCode?.nilIfBlank {
            return CountrySelectionFormatter.localizedName(for: passportCode)
        }

        return country.visaRecommendedPassportLabel?.nilIfBlank
    }

    @MainActor
    private var equalBestPassportLabels: [String] {
        guard profileVM.passportNationalities.count > 1 else { return [] }
        guard recommendedPassportLabel == nil else { return [] }
        return localizedVisaPassportLabels.count > 1 ? localizedVisaPassportLabels : []
    }

    @MainActor
    private var shouldShowPassportRecommendation: Bool {
        guard profileVM.passportNationalities.count > 1 else { return false }
        return recommendedPassportLabel != nil || equalBestPassportLabels.count > 1
    }

    private var shouldResolveVisaContextBeforeDisplay: Bool {
        guard sessionManager.isAuthenticated else { return false }
        guard profileVM.userId == sessionManager.userId else { return false }
        return !profileVM.hasLoadedPassportContext
    }

    @MainActor
    private func refreshCountryIfAvailable() async {
        let refreshStart = Date().timeIntervalSinceReferenceDate
        let iso2 = country.iso2.uppercased()

        if let cached = CountryAPI.loadCachedCountries()?.first(where: { $0.iso2.uppercased() == iso2 }) {
            country = cached
        }

        CountryDetailDebugLog.message(
            "Country refresh iso2=\(iso2) cacheHit=\(CountryAPI.loadCachedCountries()?.contains(where: { $0.iso2.uppercased() == iso2 }) == true) refreshed=false duration=\(CountryDetailDebugLog.durationText(since: refreshStart))"
        )
    }

    private func refreshCountryInBackgroundIfNeeded() {
        countryRefreshTask?.cancel()
        let iso2 = country.iso2.uppercased()

        countryRefreshTask = Task {
            let refreshStart = Date().timeIntervalSinceReferenceDate

            guard let refreshed = await CountryAPI.refreshCountriesIfNeeded(minInterval: 10 * 60)?
                .first(where: { $0.iso2.uppercased() == iso2 }) else {
                return
            }

            guard !Task.isCancelled else { return }

            await MainActor.run {
                country = refreshed
            }

            CountryDetailDebugLog.message(
                "Country refresh iso2=\(iso2) cacheHit=true refreshed=true duration=\(CountryDetailDebugLog.durationText(since: refreshStart))"
            )
        }
    }

    @MainActor
    private func refreshVisaPresentation() async {
        let refreshStart = Date().timeIntervalSinceReferenceDate
        country = await visaStore.hydrate(
            country: country,
            passportCountryCodes: profileVM.passportNationalities,
            fallbackPassportCountryCode: passportFallbackCountryCode
        )
        CountryDetailDebugLog.message(
            "Visa presentation hydrated iso2=\(country.iso2.uppercased()) passports=\(profileVM.passportNationalities.count) duration=\(CountryDetailDebugLog.durationText(since: refreshStart))"
        )
    }

    @MainActor
    private func refreshVisaPresentationInBackground(iso2: String, loadStart: TimeInterval) {
        visaPresentationTask?.cancel()
        isResolvingVisaPresentation = country.visaEaseScore == nil

        CountryDetailDebugLog.message(
            "screen.visa_presentation.background.start iso2=\(iso2) loading=\(isResolvingVisaPresentation) total_elapsed=\(CountryDetailDebugLog.durationText(since: loadStart))"
        )

        visaPresentationTask = Task { @MainActor in
            await refreshVisaPresentation()
            guard !Task.isCancelled else { return }
            guard country.iso2.uppercased() == iso2 else {
                CountryDetailDebugLog.message(
                    "screen.visa_presentation.background.discard iso2=\(iso2) current_iso2=\(country.iso2.uppercased()) total_elapsed=\(CountryDetailDebugLog.durationText(since: loadStart))"
                )
                isResolvingVisaPresentation = false
                return
            }

            isResolvingVisaPresentation = false
            CountryDetailDebugLog.message(
                "screen.visa_presentation.background.finish iso2=\(iso2) total_elapsed=\(CountryDetailDebugLog.durationText(since: loadStart))"
            )
        }
    }
    
    var body: some View {
        if RestrictedTerritoryCatalog.contains(country.id) {
            RestrictedTerritoryDetailView(country: CountryAPI.restrictedTerritories.first { $0.id == country.id } ?? country)
        } else {
            regularCountryBody
        }
    }

    private var regularCountryBody: some View {
        Group {
            if isPreparingContent {
                CountryDetailLoadingView(countryName: country.localizedDisplayName)
            } else {
                GeometryReader { geometry in
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(spacing: 20) {

                                // Header polaroid style
                                CountryHeaderCard(country: displayedCountry)

                                scrapbookSection {
                                    CountryOverviewCard(country: displayedCountry, allowsMapExpansion: true)
                                }

                                if sessionManager.isAuthenticated {
                                    scrapbookSection {
                                        CountryFriendEngagementPreviewCard(
                                            country: displayedCountry,
                                            engagement: engagementVM.engagement,
                                            isLoading: engagementVM.isLoading,
                                            onOpen: {
                                                activeSheet = .engagement
                                            }
                                        )
                                    }
                                }

                                // Advisory card stack
                                scrapbookSection {
                                    CountryAdvisoryCard(
                                        country: displayedCountry,
                                        weightPercentage: weightsStore.advisoryPercentage
                                    )
                                }

                                // Seasonality card stack
                                scrapbookSection {
                                    CountrySeasonalityCard(
                                        country: displayedCountry,
                                        weightPercentage: weightsStore.seasonalityPercentage
                                    )
                                }

                                // Visa card stack
                                scrapbookSection {
                                    CountryVisaCard(
                                        country: displayedCountry,
                                        weightPercentage: weightsStore.visaPercentage,
                                        isLoading: isResolvingVisaContext || isResolvingVisaPresentation,
                                        passportLabel: visaPassportLabel,
                                        recommendedPassportLabel: recommendedPassportLabel,
                                        equalBestPassportLabels: equalBestPassportLabels,
                                        showPassportRecommendation: shouldShowPassportRecommendation,
                                        showsPassportSetupPrompt: shouldPromptForPassportSetup,
                                        onOpenPassportSettings: {
                                            guard let userId = sessionManager.userId else { return }
                                            activeSheet = .passportSettings(userId)
                                        }
                                    )
                                }

                                // Affordability card stack
                                if displayedCountry.affordabilityScore != nil {
                                    scrapbookSection {
                                        CountryAffordabilityCard(
                                            country: displayedCountry,
                                            weightPercentage: weightsStore.affordabilityPercentage
                                        )
                                    }
                                }

                                scrapbookSection {
                                    if shouldShowLanguageCompatibilityLoading {
                                        CountryLanguageCompatibilityLoadingCard(
                                            weightPercentage: weightsStore.languagePercentage
                                        )
                                    } else {
                                        CountryLanguageCompatibilityCard(
                                            result: languageCompatibility,
                                            countryLanguages: countryLanguageProfile?.languages ?? [],
                                            weightPercentage: weightsStore.languagePercentage
                                        )
                                    }
                                }
                            }
                            .id("countryDetailTop")
                            .padding(.top, 24)
                            .padding(.horizontal)
                            .padding(.bottom, 16)
                            .frame(width: geometry.size.width, alignment: .top)
                        }
                        .floatingDockViewport()
                    }
                }
            }
        }
        .background(
            ZStack {
                Image("travel5")
                    .resizable()
                    .scaledToFill()
                    .ignoresSafeArea()

                Color(red: 0.97, green: 0.95, blue: 0.90)
                    .opacity(0.22)
                    .ignoresSafeArea()

                LinearGradient(
                    colors: [
                        Color.white.opacity(0.18),
                        Color(red: 0.97, green: 0.95, blue: 0.90).opacity(0.08),
                        Color.black.opacity(0.03)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()
            }
        )
        .preferredColorScheme(.light)
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(false)
        .pageRefresh(scope: country.iso2.uppercased() + (sessionManager.userId?.uuidString ?? "guest")) {
            let loadStart = Date().timeIntervalSinceReferenceDate
            let iso2 = country.iso2.uppercased()
            let shouldResolveVisaContext = shouldResolveVisaContextBeforeDisplay
            isPreparingContent = false
            isResolvingVisaContext = shouldResolveVisaContext

            if countryLanguageProfile?.countryISO2.uppercased() != iso2 {
                countryLanguageProfile = nil
                CountryDetailDebugLog.message(
                    "screen.language_profile.cleared iso2=\(iso2) reason=different_or_empty_previous"
                )
            } else {
                CountryDetailDebugLog.message(
                    "screen.language_profile.preserved iso2=\(iso2) language_count=\(countryLanguageProfile?.languages.count ?? 0) preview=[\(CountryDetailDebugLog.languageSummary(countryLanguageProfile?.languages ?? []))]"
                )
            }

            CountryDetailDebugLog.message(
                "screen.load.start iso2=\(iso2) country=\(country.localizedDisplayName) raw_name=\(country.name) id=\(country.id) shouldResolveVisaContext=\(shouldResolveVisaContext) authenticated=\(sessionManager.isAuthenticated) session_user=\(sessionManager.userId?.uuidString ?? "nil") profile_user=\(profileVM.userId.uuidString) profile_loaded=\(profileVM.profile != nil) profile_languages=\(profileVM.profile?.languages.count ?? 0) passport_context_loaded=\(profileVM.hasLoadedPassportContext)"
            )

            engagementVM.load(
                countryCode: country.iso2,
                currentUserId: sessionManager.userId,
                isAuthenticated: sessionManager.isAuthenticated
            )
            startLanguageProfileLoadInBackground(iso2: iso2, loadStart: loadStart)
            await seedCurrentUserProfileForLanguageCard(loadStart: loadStart)

            await refreshCountryIfAvailable()
            if let fresh = await CountryAPI.refreshCountriesIfNeeded(minInterval: 0)?
                .first(where: { $0.iso2.uppercased() == iso2 }),
               !Task.isCancelled, country.iso2.uppercased() == iso2 {
                country = fresh
            }
            await refreshVisaPresentation()
            startPassportContextWarmupIfNeeded(
                shouldResolveVisaContext: shouldResolveVisaContext,
                iso2: iso2,
                loadStart: loadStart
            )

            CountryDetailDebugLog.message(
                "screen.load.finish iso2=\(iso2) languageProfileLoaded=\(countryLanguageProfile != nil) profile_loaded=\(profileVM.profile != nil) profile_languages=\(profileVM.profile?.languages.count ?? 0) duration=\(CountryDetailDebugLog.durationText(since: loadStart))"
            )
        }
        .onAppear {
            CountryDetailDebugLog.message(
                "screen.appear iso2=\(country.iso2.uppercased()) country=\(country.localizedDisplayName) profile_loaded=\(profileVM.profile != nil) profile_user=\(profileVM.userId.uuidString) session_user=\(sessionManager.userId?.uuidString ?? "nil") language_profile_loaded=\(countryLanguageProfile != nil)"
            )
        }
        .onReceive(profileVM.$profile) { profile in
            CountryDetailDebugLog.message(
                "profile.publisher iso2=\(country.iso2.uppercased()) profile_loaded=\(profile != nil) profile_user=\(profileVM.userId.uuidString) language_count=\(profile?.languages.count ?? 0) language_preview=[\(CountryDetailDebugLog.profileLanguageSummary(profile?.languages ?? []))]"
            )
        }
        .onChange(of: countryLanguageProfile?.countryISO2) { _, newISO2 in
            CountryDetailDebugLog.message(
                "language_profile.state_change current_iso2=\(country.iso2.uppercased()) profile_iso2=\(newISO2 ?? "nil") language_count=\(countryLanguageProfile?.languages.count ?? 0) preview=[\(CountryDetailDebugLog.languageSummary(countryLanguageProfile?.languages ?? []))]"
            )
        }
        .onDisappear {
            CountryDetailDebugLog.message(
                "screen.disappear iso2=\(country.iso2.uppercased()) language_profile_loaded=\(countryLanguageProfile != nil) profile_loaded=\(profileVM.profile != nil)"
            )
            countryRefreshTask?.cancel()
            profileWarmupTask?.cancel()
            passportContextWarmupTask?.cancel()
            languageProfileTask?.cancel()
            visaPresentationTask?.cancel()
            engagementVM.cancel()
        }
        .onChange(of: profileVM.passportPreferences) { _, _ in
            Task {
                await refreshVisaPresentation()
            }
        }
        .fullScreenCover(item: $activeSheet) { sheet in
            switch sheet {
            case .engagement:
                CountryFriendEngagementSheet(
                    country: displayedCountry,
                    engagement: engagementVM.engagement
                )
            case .profile(let userId):
                CountryFriendProfileSheet(userId: userId)
            case .passportSettings(let userId):
                CountryPassportSettingsSheet(userId: userId, profileVM: profileVM)
            }
        }
    }

    private func loadLanguageProfileForScreen(iso2: String, loadStart: TimeInterval) async -> CountryLanguageProfile? {
        let languageStart = Date().timeIntervalSinceReferenceDate
        CountryDetailDebugLog.message(
            "screen.language_profile.load.start iso2=\(iso2) total_elapsed=\(CountryDetailDebugLog.durationText(since: loadStart))"
        )

        do {
            let profile = try await loadLanguageProfileWithTimeout(iso2: iso2)
            CountryDetailDebugLog.message(
                "screen.language_profile.load.finish iso2=\(iso2) loaded=\(profile != nil) language_count=\(profile?.languages.count ?? 0) source=\(profile?.source ?? "nil") source_version=\(profile?.sourceVersion ?? "nil") evidence=\(profile?.evidence.count ?? 0) preview=[\(CountryDetailDebugLog.languageSummary(profile?.languages ?? []))] duration=\(CountryDetailDebugLog.durationText(since: languageStart)) total_elapsed=\(CountryDetailDebugLog.durationText(since: loadStart))"
            )
            return profile
        } catch {
            if case CountryLanguageProfileTimeoutError.timedOut = error {
                CountryDetailDebugLog.message(
                    "screen.language_profile.load.timeout iso2=\(iso2) duration=\(CountryDetailDebugLog.durationText(since: languageStart)) total_elapsed=\(CountryDetailDebugLog.durationText(since: loadStart))"
                )
            } else {
                CountryDetailDebugLog.message(
                    "screen.language_profile.load.error iso2=\(iso2) error_type=\(String(describing: type(of: error))) error=\(error.localizedDescription) duration=\(CountryDetailDebugLog.durationText(since: languageStart)) total_elapsed=\(CountryDetailDebugLog.durationText(since: loadStart))"
                )
            }
            return nil
        }
    }

    private func loadLanguageProfileWithTimeout(
        iso2: String,
        timeoutNanoseconds: UInt64 = 2_000_000_000
    ) async throws -> CountryLanguageProfile? {
        try await withThrowingTaskGroup(of: CountryLanguageProfile?.self) { group in
            group.addTask {
                try await CountryLanguageProfileStore.shared.profile(for: iso2)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: timeoutNanoseconds)
                throw CountryLanguageProfileTimeoutError.timedOut
            }

            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
    }

    private func loadLanguageProfileAfterTimeout(iso2: String, loadStart: TimeInterval) async -> CountryLanguageProfile? {
        let retryStart = Date().timeIntervalSinceReferenceDate
        CountryDetailDebugLog.message(
            "screen.language_profile.retry_after_timeout.start iso2=\(iso2) total_elapsed=\(CountryDetailDebugLog.durationText(since: loadStart))"
        )

        do {
            let profile = try await CountryLanguageProfileStore.shared.refreshProfile(for: iso2)
            CountryDetailDebugLog.message(
                "screen.language_profile.retry_after_timeout.finish iso2=\(iso2) loaded=\(profile != nil) language_count=\(profile?.languages.count ?? 0) duration=\(CountryDetailDebugLog.durationText(since: retryStart)) total_elapsed=\(CountryDetailDebugLog.durationText(since: loadStart))"
            )
            return profile
        } catch {
            CountryDetailDebugLog.message(
                "screen.language_profile.retry_after_timeout.error iso2=\(iso2) error_type=\(String(describing: type(of: error))) error=\(error.localizedDescription) duration=\(CountryDetailDebugLog.durationText(since: retryStart)) total_elapsed=\(CountryDetailDebugLog.durationText(since: loadStart))"
            )
            return nil
        }
    }

    @MainActor
    private func startLanguageProfileLoadInBackground(iso2: String, loadStart: TimeInterval) {
        languageProfileTask?.cancel()
        isLoadingLanguageCompatibility = true
        CountryDetailDebugLog.message(
            "screen.language_profile.background.start iso2=\(iso2) total_elapsed=\(CountryDetailDebugLog.durationText(since: loadStart))"
        )

        languageProfileTask = Task {
            let profile = await loadLanguageProfileForScreen(iso2: iso2, loadStart: loadStart)
            guard !Task.isCancelled else { return }

            await MainActor.run {
                guard country.iso2.uppercased() == iso2 else {
                    CountryDetailDebugLog.message(
                        "screen.language_profile.background.discard iso2=\(iso2) current_iso2=\(country.iso2.uppercased()) total_elapsed=\(CountryDetailDebugLog.durationText(since: loadStart))"
                    )
                    isLoadingLanguageCompatibility = false
                    return
                }

                countryLanguageProfile = profile
                CountryDetailDebugLog.message(
                    "screen.language_profile.assigned iso2=\(iso2) loaded=\(countryLanguageProfile != nil) language_count=\(countryLanguageProfile?.languages.count ?? 0) preview=[\(CountryDetailDebugLog.languageSummary(countryLanguageProfile?.languages ?? []))] total_duration=\(CountryDetailDebugLog.durationText(since: loadStart))"
                )
            }

            guard profile == nil else {
                await MainActor.run {
                    isLoadingLanguageCompatibility = false
                }
                return
            }

            let retryProfile = await loadLanguageProfileAfterTimeout(iso2: iso2, loadStart: loadStart)
            guard !Task.isCancelled else { return }

            await MainActor.run {
                guard country.iso2.uppercased() == iso2 else {
                    CountryDetailDebugLog.message(
                        "screen.language_profile.retry_after_timeout.discard iso2=\(iso2) current_iso2=\(country.iso2.uppercased()) total_elapsed=\(CountryDetailDebugLog.durationText(since: loadStart))"
                    )
                    isLoadingLanguageCompatibility = false
                    return
                }

                countryLanguageProfile = retryProfile
                isLoadingLanguageCompatibility = false
                CountryDetailDebugLog.message(
                    "screen.language_profile.retry_after_timeout.assigned iso2=\(iso2) loaded=\(countryLanguageProfile != nil) language_count=\(countryLanguageProfile?.languages.count ?? 0) preview=[\(CountryDetailDebugLog.languageSummary(countryLanguageProfile?.languages ?? []))] total_duration=\(CountryDetailDebugLog.durationText(since: loadStart))"
                )
            }
        }
    }

    @MainActor
    private func seedCurrentUserProfileForLanguageCard(loadStart: TimeInterval) async {
        guard sessionManager.isAuthenticated else {
            CountryDetailDebugLog.message(
                "screen.profile.load.skipped reason=unauthenticated total_elapsed=\(CountryDetailDebugLog.durationText(since: loadStart))"
            )
            return
        }

        guard !isCurrentUserProfileAvailable() else {
            logCurrentUserProfileAlreadyAvailable(loadStart: loadStart)
            return
        }

        let profileStart = Date().timeIntervalSinceReferenceDate
        CountryDetailDebugLog.message(
            "screen.profile.seed.start profile_user=\(profileVM.userId.uuidString) session_user=\(sessionManager.userId?.uuidString ?? "nil") profile_loaded=\(profileVM.profile != nil) total_elapsed=\(CountryDetailDebugLog.durationText(since: loadStart))"
        )

        profileWarmupTask?.cancel()
        profileWarmupTask = Task { @MainActor in
            let backgroundStart = Date().timeIntervalSinceReferenceDate
            CountryDetailDebugLog.message(
                "screen.profile.background.start profile_user=\(profileVM.userId.uuidString) total_elapsed=\(CountryDetailDebugLog.durationText(since: loadStart))"
            )
            await profileVM.loadIfNeeded()
            guard !Task.isCancelled else { return }
            CountryDetailDebugLog.message(
                "screen.profile.background.finish profile_loaded=\(profileVM.profile != nil) profile_languages=\(profileVM.profile?.languages.count ?? 0) language_preview=[\(CountryDetailDebugLog.profileLanguageSummary(profileVM.profile?.languages ?? []))] duration=\(CountryDetailDebugLog.durationText(since: backgroundStart)) total_elapsed=\(CountryDetailDebugLog.durationText(since: loadStart))"
            )
        }

        for _ in 0..<5 {
            if profileVM.profile?.id == profileVM.userId {
                CountryDetailDebugLog.message(
                    "screen.profile.seed.finish profile_loaded=true profile_languages=\(profileVM.profile?.languages.count ?? 0) language_preview=[\(CountryDetailDebugLog.profileLanguageSummary(profileVM.profile?.languages ?? []))] duration=\(CountryDetailDebugLog.durationText(since: profileStart)) total_elapsed=\(CountryDetailDebugLog.durationText(since: loadStart))"
                )
                return
            }

            try? await Task.sleep(nanoseconds: 50_000_000)
        }

        CountryDetailDebugLog.message(
            "screen.profile.seed.deferred profile_loaded=\(profileVM.profile != nil) profile_languages=\(profileVM.profile?.languages.count ?? 0) duration=\(CountryDetailDebugLog.durationText(since: profileStart)) total_elapsed=\(CountryDetailDebugLog.durationText(since: loadStart))"
        )
    }

    @MainActor
    private func startPassportContextWarmupIfNeeded(
        shouldResolveVisaContext: Bool,
        iso2: String,
        loadStart: TimeInterval
    ) {
        guard shouldResolveVisaContext else {
            isResolvingVisaContext = false
            return
        }

        CountryDetailDebugLog.message(
            "screen.passport_context.background.start iso2=\(iso2) profile_user=\(profileVM.userId.uuidString) session_user=\(sessionManager.userId?.uuidString ?? "nil") total_elapsed=\(CountryDetailDebugLog.durationText(since: loadStart))"
        )

        passportContextWarmupTask?.cancel()
        passportContextWarmupTask = Task { @MainActor in
            let passportStart = Date().timeIntervalSinceReferenceDate
            await profileVM.loadPassportContextIfNeeded()
            guard !Task.isCancelled else { return }
            await refreshVisaPresentation()
            isResolvingVisaContext = false
            CountryDetailDebugLog.message(
                "screen.passport_context.background.finish iso2=\(iso2) passports=\(profileVM.passportNationalities.count) duration=\(CountryDetailDebugLog.durationText(since: passportStart)) total_elapsed=\(CountryDetailDebugLog.durationText(since: loadStart))"
            )
        }

        if profileVM.passportNationalities.isEmpty {
            isResolvingVisaContext = false
            CountryDetailDebugLog.message(
                "screen.passport_context.background.placeholder_ready iso2=\(iso2) reason=no_cached_passports total_elapsed=\(CountryDetailDebugLog.durationText(since: loadStart))"
            )
        }
    }

    private func isCurrentUserProfileAvailable() -> Bool {
        profileVM.profile?.id == profileVM.userId
    }

    private func logCurrentUserProfileAlreadyAvailable(loadStart: TimeInterval) {
        CountryDetailDebugLog.message(
            "screen.profile.load.skipped reason=already_available profile_languages=\(profileVM.profile?.languages.count ?? 0) total_elapsed=\(CountryDetailDebugLog.durationText(since: loadStart))"
        )
    }

    private func scrapbookSection<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .padding()
            .background(
                Theme.countryDetailCardBackground(corner: 20)
            )
            .shadow(color: .black.opacity(0.08), radius: 12, y: 8)
    }


}

private extension String {
    var nilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

private enum CountryDetailSheet: Identifiable {
    case engagement
    case profile(UUID)
    case passportSettings(UUID)

    var id: String {
        switch self {
        case .engagement:
            return "engagement"
        case .profile(let userId):
            return "profile-\(userId.uuidString)"
        case .passportSettings(let userId):
            return "passport-settings-\(userId.uuidString)"
        }
    }
}

private struct SelectedFriendProfile: Identifiable {
    let id: UUID
}

private struct CountryFriendEngagement {
    let totalFriends: Int
    let visited: [Profile]
    let bucketList: [Profile]
    let fromHere: [Profile]

    static let empty = CountryFriendEngagement(
        totalFriends: 0,
        visited: [],
        bucketList: [],
        fromHere: []
    )

    var hasMatches: Bool {
        !visited.isEmpty || !bucketList.isEmpty || !fromHere.isEmpty
    }
}

@MainActor
private final class CountryFriendEngagementViewModel: ObservableObject {
    @Published private(set) var engagement: CountryFriendEngagement = .empty
    @Published private(set) var isLoading = false

    private let service = CountryFriendEngagementService()
    private var loadTask: Task<Void, Never>?

    func cancel() {
        loadTask?.cancel()
        loadTask = nil
        isLoading = false
    }

    func load(countryCode: String, currentUserId: UUID?, isAuthenticated: Bool) {
        loadTask?.cancel()
        let normalizedCountryCode = countryCode.uppercased()

        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }

            let loadStart = Date().timeIntervalSinceReferenceDate
            guard isAuthenticated, let currentUserId else {
                engagement = .empty
                isLoading = false
                CountryDetailDebugLog.message(
                    "Friend engagement skipped country=\(normalizedCountryCode) authenticated=\(isAuthenticated) duration=\(CountryDetailDebugLog.durationText(since: loadStart))"
                )
                return
            }

            isLoading = true

            do {
                engagement = try await service.fetchEngagement(
                    for: countryCode,
                    currentUserId: currentUserId
                )
                CountryDetailDebugLog.message(
                    "Friend engagement loaded country=\(normalizedCountryCode) totalFriends=\(engagement.totalFriends) duration=\(CountryDetailDebugLog.durationText(since: loadStart))"
                )
            } catch is CancellationError {
                CountryDetailDebugLog.message(
                    "Friend engagement cancelled country=\(normalizedCountryCode) duration=\(CountryDetailDebugLog.durationText(since: loadStart))"
                )
            } catch {
                engagement = .empty
                CountryDetailDebugLog.message(
                    "Friend engagement failed country=\(normalizedCountryCode) duration=\(CountryDetailDebugLog.durationText(since: loadStart)) error=\(error.localizedDescription)"
                )
            }

            isLoading = false
        }
    }
}

private struct EngagementUserRow: Decodable {
    let userId: UUID

    enum CodingKeys: String, CodingKey {
        case userId = "user_id"
    }
}

private struct CountryFriendEngagementService {
    private let supabase = SupabaseManager.shared
    private let friendService = FriendService(supabase: .shared)

    func fetchEngagement(
        for countryCode: String,
        currentUserId: UUID
    ) async throws -> CountryFriendEngagement {
        let fetchStart = Date().timeIntervalSinceReferenceDate
        let normalizedCountryCode = countryCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let friends: [Profile]
        if let cachedFriends = friendService.cachedFriends(for: currentUserId) {
            friends = cachedFriends
            CountryDetailDebugLog.message(
                "Engagement friends cache hit country=\(normalizedCountryCode) count=\(friends.count) duration=\(CountryDetailDebugLog.durationText(since: fetchStart))"
            )
        } else {
            friends = try await friendService.fetchFriends(for: currentUserId)
            CountryDetailDebugLog.message(
                "Engagement friends fetched country=\(normalizedCountryCode) count=\(friends.count) duration=\(CountryDetailDebugLog.durationText(since: fetchStart))"
            )
        }

        try Task.checkCancellation()

        guard !friends.isEmpty else {
            return .empty
        }

        let friendIds = friends.map(\.id)
        let profilesById = Dictionary(uniqueKeysWithValues: friends.map { ($0.id, $0) })

        async let visitedIds = fetchFriendIDs(
            in: "user_traveled",
            countryCode: normalizedCountryCode,
            friendIds: friendIds
        )
        async let bucketIds = fetchFriendIDs(
            in: "user_bucket_list",
            countryCode: normalizedCountryCode,
            friendIds: friendIds
        )

        let fromHere = friends
            .filter { profile in
                profile.homeCountryCodes.contains { homeCountryCode in
                    homeCountryCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == normalizedCountryCode
                }
            }
            .sorted(by: profileSort)

        return CountryFriendEngagement(
            totalFriends: friends.count,
            visited: profiles(for: try await visitedIds, from: profilesById),
            bucketList: profiles(for: try await bucketIds, from: profilesById),
            fromHere: fromHere
        )
    }

    private func fetchFriendIDs(
        in table: String,
        countryCode: String,
        friendIds: [UUID]
    ) async throws -> Set<UUID> {
        try Task.checkCancellation()

        let response: PostgrestResponse<[EngagementUserRow]> = try await supabase.client
            .from(table)
            .select("user_id")
            .eq("country_id", value: countryCode)
            .in("user_id", values: friendIds.map(\.uuidString))
            .limit(1000)
            .execute()

        try Task.checkCancellation()
        return Set(response.value.map(\.userId))
    }

    private func profiles(
        for ids: Set<UUID>,
        from profilesById: [UUID: Profile]
    ) -> [Profile] {
        ids.compactMap { profilesById[$0] }
            .sorted(by: profileSort)
    }

    private func profileSort(lhs: Profile, rhs: Profile) -> Bool {
        let lhsName = lhs.fullName.trimmingCharacters(in: .whitespacesAndNewlines)
        let rhsName = rhs.fullName.trimmingCharacters(in: .whitespacesAndNewlines)

        if lhsName.isEmpty || rhsName.isEmpty {
            return lhs.username.localizedCaseInsensitiveCompare(rhs.username) == .orderedAscending
        }

        return lhsName.localizedCaseInsensitiveCompare(rhsName) == .orderedAscending
    }
}

private struct CountryFriendEngagementPreviewCard: View {
    let country: Country
    let engagement: CountryFriendEngagement
    let isLoading: Bool
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 14) {
                friendPreviewStack

                VStack(alignment: .leading, spacing: 4) {
                    Text("country_detail.friends.preview_title")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    if isLoading {
                        Text(country.localizedDisplayName)
                            .font(TAFTypography.body(.semibold))
                            .foregroundStyle(.primary)

                        Text("country_detail.friends.loading_signals")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(country.localizedDisplayName)
                            .font(TAFTypography.body(.semibold))
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)

                        Text(secondaryCopy)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary.opacity(0.7))
            }
        }
        .buttonStyle(.plain)
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.countryDetailCardBackground(corner: 14))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var secondaryCopy: String {
        if engagement.totalFriends == 0 {
            return String(localized: "country_detail.friends.unlock_signals")
        }

        let parts = [
            summaryPart(count: engagement.visited.count, singular: String(localized: "country_detail.friends.visited")),
            summaryPart(count: engagement.bucketList.count, singular: String(localized: "country_detail.friends.want_to_go")),
            summaryPart(count: engagement.fromHere.count, singular: String(localized: "country_detail.friends.from_here"))
        ]
        .compactMap { $0 }

        if parts.isEmpty {
            return String(format: String(localized: "country_detail.friends.no_signals_format"), locale: AppDisplayLocale.current, engagement.totalFriends)
        }

        return parts.joined(separator: " • ")
    }

    private func summaryPart(count: Int, singular: String) -> String? {
        guard count > 0 else { return nil }
        return "\(count) \(singular)"
    }

    private var friendPreviewStack: some View {
        ZStack(alignment: .leading) {
            if previewProfiles.isEmpty {
                Circle()
                    .fill(Color.black.opacity(0.08))
                    .frame(width: 48, height: 48)
                    .overlay {
                        Image(systemName: "person.2.fill")
                            .foregroundStyle(.secondary)
                    }
            } else {
                ForEach(Array(previewProfiles.enumerated()), id: \.element.id) { index, profile in
                    FriendAvatarView(profile: profile)
                        .frame(width: 42, height: 42)
                        .overlay(
                            Circle()
                                .stroke(Color.white.opacity(0.9), lineWidth: 2)
                        )
                        .offset(x: CGFloat(index) * 22)
                        .zIndex(Double(previewProfiles.count - index))
                }
            }
        }
        .frame(width: previewStackWidth, height: 48, alignment: .leading)
    }

    private var previewProfiles: [Profile] {
        var seen = Set<UUID>()
        let combined = engagement.visited + engagement.fromHere + engagement.bucketList

        return combined.filter { profile in
            seen.insert(profile.id).inserted
        }
        .prefix(3)
        .map { $0 }
    }

    private var previewStackWidth: CGFloat {
        previewProfiles.isEmpty ? 48 : CGFloat(42 + max(previewProfiles.count - 1, 0) * 22)
    }
}

private struct CountryFriendEngagementCard: View {
    let country: Country
    let engagement: CountryFriendEngagement
    let onSelectProfile: (UUID) -> Void

    var body: some View {
        ZStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 14) {
                    engagementGroup(
                        title: String(localized: "country_detail.friends.visited"),
                        symbol: "checkmark.circle.fill",
                        tint: Color(red: 0.38, green: 0.56, blue: 0.34),
                        profiles: engagement.visited
                    )
                    engagementGroup(
                        title: String(localized: "country_detail.friends.bucket_list"),
                        symbol: "bookmark.fill",
                        tint: Color(red: 0.72, green: 0.46, blue: 0.20),
                        profiles: engagement.bucketList
                    )
                    engagementGroup(
                        title: String(localized: "country_detail.friends.from_here"),
                        symbol: "house.fill",
                        tint: Color(red: 0.46, green: 0.47, blue: 0.60),
                        profiles: engagement.fromHere
                    )
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(Color(red: 0.96, green: 0.92, blue: 0.85).opacity(0.88))
                    .overlay(
                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                            .fill(Color.white.opacity(0.16))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                            .stroke(Color.white.opacity(0.42), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.14), radius: 14, y: 8)
            )
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))

            HStack {
                Theme.tape(width: 68, height: 18)
                Spacer()
                Theme.tape(width: 54, height: 16)
            }
            .padding(.horizontal, 42)
            .offset(y: -9)
        }
    }

    @ViewBuilder
    private func engagementGroup(
        title: String,
        symbol: String,
        tint: Color,
        profiles: [Profile]
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(title, systemImage: symbol)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(tint)

                Spacer()

                Text(AppNumberFormatting.integerString(profiles.count))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            if profiles.isEmpty {
                Text("country_detail.friends.nobody_yet")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 8) {
                    ForEach(profiles, id: \.id) { profile in
                        Button {
                            onSelectProfile(profile.id)
                        } label: {
                            HStack(spacing: 12) {
                                FriendAvatarView(profile: profile)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(profile.fullName.isEmpty ? profile.username : profile.fullName)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)

                                    Text("@\(profile.username)")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }

                                Spacer()

                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.secondary.opacity(0.7))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(Color(red: 0.99, green: 0.97, blue: 0.93).opacity(0.92))
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }
}

private struct FriendAvatarView: View {
    let profile: Profile

    @State private var appearedAt = Date().timeIntervalSinceReferenceDate
    @State private var lastLoggedPhase: String?

    var body: some View {
        Group {
            if let avatarURL = profile.avatarUrl,
               !avatarURL.isEmpty,
               let url = URL(string: avatarURL) {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .empty:
                        fallbackAvatar
                            .onAppear {
                                logPhase("loading", avatarURL: avatarURL)
                            }
                    case .success(let image):
                        image
                            .resizable()
                            .scaledToFill()
                            .onAppear {
                                logPhase("success", avatarURL: avatarURL)
                            }
                    case .failure(let error):
                        fallbackAvatar
                            .onAppear {
                                logPhase("failure", avatarURL: avatarURL, error: error.localizedDescription)
                            }
                    @unknown default:
                        fallbackAvatar
                            .onAppear {
                                logPhase("unknown", avatarURL: avatarURL)
                            }
                    }
                }
            } else {
                fallbackAvatar
                    .onAppear {
                        logPhase("no_avatar", avatarURL: nil)
                    }
            }
        }
        .frame(width: 38, height: 38)
        .clipShape(Circle())
        .onAppear {
            appearedAt = Date().timeIntervalSinceReferenceDate
            lastLoggedPhase = nil
            CountryDetailDebugLog.message(
                "friend.avatar.appear profile=\(profile.id.uuidString) username=\(logField(profile.username)) " +
                "has_avatar=\((profile.avatarUrl?.isEmpty == false)) avatar=\(logField(profile.avatarUrl))"
            )
        }
        .onDisappear {
            CountryDetailDebugLog.message(
                "friend.avatar.disappear profile=\(profile.id.uuidString) username=\(logField(profile.username)) " +
                "last_phase=\(lastLoggedPhase ?? "nil") duration=\(CountryDetailDebugLog.durationText(since: appearedAt))"
            )
        }
    }

    private var fallbackAvatar: some View {
        ZStack {
            Circle()
                .fill(Color.black.opacity(0.08))

            Image(systemName: "person.crop.circle.fill")
                .resizable()
                .scaledToFit()
                .foregroundStyle(.secondary)
                .padding(4)
        }
    }

    private func logPhase(_ phase: String, avatarURL: String?, error: String? = nil) {
        guard lastLoggedPhase != phase else { return }
        lastLoggedPhase = phase

        CountryDetailDebugLog.message(
            "friend.avatar.phase profile=\(profile.id.uuidString) username=\(logField(profile.username)) " +
            "phase=\(phase) elapsed=\(CountryDetailDebugLog.durationText(since: appearedAt)) " +
            "avatar=\(logField(avatarURL)) error=\(logField(error))"
        )
    }

    private func logField(_ value: String?) -> String {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "nil" : trimmed
    }
}

private struct CountryFriendProfileSheet: View {
    let userId: UUID

    @Environment(\.dismiss) private var dismiss
    @StateObject private var socialNav = SocialNavigationController()

    var body: some View {
        NavigationStack(path: $socialNav.path) {
            ProfileView(userId: userId, showsBackButton: true)
                .environmentObject(socialNav)
                .navigationDestination(for: SocialRoute.self) { route in
                    socialDestination(route)
                }
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            dismiss()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(.black)
                        }
                    }
                }
        }
    }

    @ViewBuilder
    private func socialDestination(_ route: SocialRoute) -> some View {
        switch route {
        case .profile(let routeUserId):
            ProfileView(userId: routeUserId, showsBackButton: true)
                .environmentObject(socialNav)
        case .friends(let routeUserId):
            FriendsView(userId: routeUserId, showsBackButton: true)
                .environmentObject(socialNav)
        case .friendMap(let routeUserId):
            FriendMapView(userID: routeUserId)
                .environmentObject(socialNav)
        case .friendRequests:
            FriendRequestsView()
                .environmentObject(socialNav)
        case .country(let country):
            CountryDetailView(country: country)
        }
    }
}

private struct CountryPassportSettingsSheet: View {
    let userId: UUID
    @ObservedObject var profileVM: ProfileViewModel

    var body: some View {
        NavigationStack {
            ProfileSettingsView(
                profileVM: profileVM,
                viewedUserId: userId
            )
        }
    }
}

private struct CountryFriendEngagementSheet: View {
    let country: Country
    let engagement: CountryFriendEngagement

    @Environment(\.dismiss) private var dismiss
    @State private var selectedProfile: SelectedFriendProfile?

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.pageBackground("travel3", tint: 0.08)
                    .ignoresSafeArea()

                VStack(spacing: 0) {
                    ZStack(alignment: .topTrailing) {
                        Theme.titleBanner("\(country.localizedDisplayName) \(country.flagEmoji)")

                        Button {
                            dismiss()
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(.ultraThinMaterial)
                                    .frame(width: 40, height: 40)

                                Image(systemName: "xmark")
                                    .font(.system(size: 16, weight: .bold))
                                    .foregroundStyle(.black)
                            }
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 14)
                        .padding(.trailing, 18)
                    }

                    ScrollView {
                        VStack(spacing: 18) {
                            CountryFriendEngagementCard(
                                country: country,
                                engagement: engagement,
                                onSelectProfile: { userId in
                                    selectedProfile = SelectedFriendProfile(id: userId)
                                }
                            )
                            .padding(.horizontal)
                            .padding(.top, 12)
                            .padding(.bottom, 24)
                        }
                    }
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .sheet(item: $selectedProfile) { selectedProfile in
                CountryFriendProfileSheet(userId: selectedProfile.id)
            }
        }
    }
}

private struct CountryLanguageProfile: Decodable {
    let countryISO2: String
    let source: String?
    let sourceVersion: String?
    let notes: String?
    let evidence: [CountryLanguageEvidence]
    let languages: [CountryLanguageCoverage]
    let baselineSource: String?

    enum CodingKeys: String, CodingKey {
        case countryISO2 = "country_iso2"
        case source
        case sourceVersion = "source_version"
        case notes
        case evidence
        case languages
        case baselineSource = "baseline_source"
    }

    var sourceEvidence: CountryLanguageEvidence? {
        let normalizedSource = source?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedBaselineSource = baselineSource?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if normalizedSource == "cldr_territory_language_info"
            || normalizedBaselineSource == "cldr_territory_language_info" {
            return CountryLanguageEvidence(
                kind: "baseline_source",
                title: String(localized: "country_detail.language.source_cldr_title"),
                url: URL(string: "https://github.com/unicode-org/cldr/blob/main/common/supplemental/supplementalData.xml"),
                note: String(localized: "country_detail.language.source_cldr_note")
            )
        }

        return nil
    }
}

struct CountryLanguageCoverage: Decodable, Hashable {
    let code: String
    let type: String
    let coverage: Double
}

private struct CountryLanguageEvidence: Decodable, Hashable {
    let kind: String?
    let title: String?
    let url: URL?
    let note: String?
}

private struct CountryLanguageCompatibilityResult {
    let score: Int
    let headline: String
    let detail: String?
    let primaryLanguageCode: String
    let evidence: CountryLanguageEvidence?

    var evidenceLinkLabel: String {
        guard let evidence else { return String(localized: "country_detail.language.source") }

        if let title = evidence.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return String(
                format: String(localized: "country_detail.language.source_format"),
                locale: AppDisplayLocale.current,
                title
            )
        }

        if let host = evidence.url?.host(percentEncoded: false)?
            .replacingOccurrences(of: "www.", with: ""),
           !host.isEmpty {
            return String(
                format: String(localized: "country_detail.language.source_format"),
                locale: AppDisplayLocale.current,
                host
            )
        }

        return String(localized: "country_detail.language.source")
    }
}

private enum CountryLanguageProfileTimeoutError: Error {
    case timedOut
}

private actor CountryLanguageProfileStore {
    static let shared = CountryLanguageProfileStore()

    private var cache: [String: CountryLanguageProfile] = [:]

    func profile(for iso2: String) async throws -> CountryLanguageProfile? {
        let loadStart = Date().timeIntervalSinceReferenceDate
        let normalizedISO2 = iso2.uppercased()

        if let cached = cache[normalizedISO2] {
            CountryDetailDebugLog.message(
                "Language profile cache hit iso2=\(normalizedISO2) duration=\(CountryDetailDebugLog.durationText(since: loadStart))"
            )
            return cached
        }

        let response = try await fetchRemoteProfile(
            normalizedISO2: normalizedISO2,
            loadStart: loadStart,
            reason: "profile"
        )

        guard let profile = response.value.first else {
            CountryDetailDebugLog.message(
                "language_profile.store.remote.missing iso2=\(normalizedISO2) duration=\(CountryDetailDebugLog.durationText(since: loadStart))"
            )
            return nil
        }

        cache[normalizedISO2] = profile
        CountryDetailDebugLog.message(
            "language_profile.store.remote.success iso2=\(normalizedISO2) profile_iso2=\(profile.countryISO2) source=\(profile.source ?? "nil") source_version=\(profile.sourceVersion ?? "nil") languages=\(profile.languages.count) evidence=\(profile.evidence.count) preview=[\(CountryDetailDebugLog.languageSummary(profile.languages))] notes_present=\((profile.notes?.isEmpty == false)) duration=\(CountryDetailDebugLog.durationText(since: loadStart))"
        )
        return profile
    }

    func refreshProfile(for iso2: String) async throws -> CountryLanguageProfile? {
        let refreshStart = Date().timeIntervalSinceReferenceDate
        let normalizedISO2 = iso2.uppercased()

        CountryDetailDebugLog.message(
            "language_profile.store.refresh.start iso2=\(normalizedISO2)"
        )
        let response = try await fetchRemoteProfile(
            normalizedISO2: normalizedISO2,
            loadStart: refreshStart,
            reason: "refresh"
        )

        guard let profile = response.value.first else {
            cache.removeValue(forKey: normalizedISO2)
            CountryDetailDebugLog.message(
                "language_profile.store.refresh.missing iso2=\(normalizedISO2) cache_removed=true"
            )
            return nil
        }

        cache[normalizedISO2] = profile
        CountryDetailDebugLog.message(
            "language_profile.store.refresh.success iso2=\(normalizedISO2) languages=\(profile.languages.count) preview=[\(CountryDetailDebugLog.languageSummary(profile.languages))] duration=\(CountryDetailDebugLog.durationText(since: refreshStart))"
        )
        return profile
    }

    private func fetchRemoteProfile(
        normalizedISO2: String,
        loadStart: TimeInterval,
        reason: String
    ) async throws -> PostgrestResponse<[CountryLanguageProfile]> {
        let fullSelection = "country_iso2,source,source_version,notes,evidence,languages,baseline_source"
        let legacySelection = "country_iso2,source,source_version,notes,evidence,languages"

        do {
            return try await fetchRemoteProfile(
                normalizedISO2: normalizedISO2,
                selection: fullSelection,
                loadStart: loadStart,
                reason: reason,
                variant: "full"
            )
        } catch {
            CountryDetailDebugLog.message(
                "language_profile.store.remote.fallback iso2=\(normalizedISO2) reason=\(reason) error_type=\(String(describing: type(of: error))) error=\(error.localizedDescription) duration=\(CountryDetailDebugLog.durationText(since: loadStart))"
            )
            return try await fetchRemoteProfile(
                normalizedISO2: normalizedISO2,
                selection: legacySelection,
                loadStart: loadStart,
                reason: reason,
                variant: "legacy"
            )
        }
    }

    private func fetchRemoteProfile(
        normalizedISO2: String,
        selection: String,
        loadStart: TimeInterval,
        reason: String,
        variant: String
    ) async throws -> PostgrestResponse<[CountryLanguageProfile]> {
        CountryDetailDebugLog.message(
            "language_profile.store.remote.start iso2=\(normalizedISO2) reason=\(reason) variant=\(variant) table=country_language_profiles select=\(selection) cache_count=\(cache.count)"
        )

        let response: PostgrestResponse<[CountryLanguageProfile]> = try await SupabaseManager.shared.client
            .from("country_language_profiles")
            .select(selection)
            .eq("country_iso2", value: normalizedISO2)
            .limit(1)
            .execute()

        CountryDetailDebugLog.message(
            "language_profile.store.remote.response iso2=\(normalizedISO2) reason=\(reason) variant=\(variant) rows=\(response.value.count) duration=\(CountryDetailDebugLog.durationText(since: loadStart))"
        )
        return response
    }
}

private enum CountryLanguageCompatibilityScorer {
    static func evaluate(
        userLanguages: [Profile.LanguageJSON],
        countryProfile: CountryLanguageProfile
    ) -> CountryLanguageCompatibilityResult {
        let evidence = countryProfile.evidence.first(where: { $0.url != nil && $0.kind?.lowercased() != "inference" })
            ?? countryProfile.evidence.first(where: { $0.url != nil })
            ?? countryProfile.sourceEvidence

        CountryDetailDebugLog.message(
            "language.scorer.start country_iso2=\(countryProfile.countryISO2) user_languages=\(userLanguages.count) country_languages=\(countryProfile.languages.count) user_preview=[\(CountryDetailDebugLog.profileLanguageSummary(userLanguages))] country_preview=[\(CountryDetailDebugLog.languageSummary(countryProfile.languages))] evidence_selected=\(evidence?.title ?? "nil")"
        )

        if countryProfile.languages.isEmpty {
            CountryDetailDebugLog.message(
                "language.scorer.empty_country_languages country_iso2=\(countryProfile.countryISO2)"
            )
            return CountryLanguageCompatibilityResult(
                score: 0,
                headline: String(localized: "country_detail.language.empty.headline"),
                detail: String(localized: "country_detail.language.empty.detail"),
                primaryLanguageCode: "",
                evidence: evidence
            )
        }

        let normalizedUserLanguages = userLanguages.map { language in
            ScoredUserLanguage(
                codes: LanguageRepository.shared.compatibilityLanguageCodes(for: language.code),
                proficiency: LanguageProficiency(storageValue: language.proficiency)
            )
        }
        CountryDetailDebugLog.message(
            "language.scorer.normalized_user country_iso2=\(countryProfile.countryISO2) values=[\(normalizedUserLanguages.map { "\($0.codes.sorted().joined(separator: "/")):\($0.proficiency.storageValue)" }.joined(separator: ","))]"
        )

        let exactMatches = countryProfile.languages.compactMap { countryLanguage -> ExactLanguageMatch? in
            let normalizedCodes = LanguageRepository.shared.compatibilityLanguageCodes(for: countryLanguage.code)

            guard let userLanguage = normalizedUserLanguages.filter({ !$0.codes.isDisjoint(with: normalizedCodes) }).max(by: { $0.proficiency.normalizedScore < $1.proficiency.normalizedScore }) else {
                return nil
            }

            return ExactLanguageMatch(
                code: countryLanguage.code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                type: countryLanguage.type,
                coverage: countryLanguage.coverage,
                proficiency: userLanguage.proficiency,
                compatibility: userLanguage.proficiency.compatibilityMultiplier * countryLanguage.coverage
            )
        }

        guard let strongestMatch = exactMatches.max(by: { lhs, rhs in
            if lhs.compatibility != rhs.compatibility {
                return lhs.compatibility < rhs.compatibility
            }

            if lhs.proficiency.normalizedScore != rhs.proficiency.normalizedScore {
                return lhs.proficiency.normalizedScore < rhs.proficiency.normalizedScore
            }

            return lhs.coverage < rhs.coverage
        }) else {
            CountryDetailDebugLog.message(
                "language.scorer.no_exact_match country_iso2=\(countryProfile.countryISO2) exact_matches=0 user_languages=\(userLanguages.count) country_languages=\(countryProfile.languages.count)"
            )
            return CountryLanguageCompatibilityResult(
                score: 0,
                headline: String(localized: "country_detail.language.barrier"),
                detail: nil,
                primaryLanguageCode: "",
                evidence: evidence
            )
        }

        let score = normalizedScore(for: strongestMatch.compatibility)
        let headline = headline(for: strongestMatch, score: score)
        let detail = detailText(for: strongestMatch, allMatches: exactMatches)
        CountryDetailDebugLog.message(
            "language.scorer.result country_iso2=\(countryProfile.countryISO2) score=\(score) strongest_code=\(strongestMatch.code) type=\(strongestMatch.type) coverage=\(String(format: "%.2f", strongestMatch.coverage)) proficiency=\(strongestMatch.proficiency.storageValue) compatibility=\(String(format: "%.2f", strongestMatch.compatibility)) exact_matches=\(exactMatches.count)"
        )

        return CountryLanguageCompatibilityResult(
            score: score,
            headline: headline,
            detail: detail,
            primaryLanguageCode: strongestMatch.code,
            evidence: evidence
        )
    }

    private static func normalizedScore(for compatibility: Double) -> Int {
        switch compatibility {
        case 0.65...:
            return 100
        case 0.30...:
            return 50
        default:
            return 0
        }
    }

    private static func headline(for match: ExactLanguageMatch, score: Int) -> String {
        let languageName = LanguageRepository.shared.localizedDisplayName(for: match.code)

        switch score {
        case 100:
            return String(format: String(localized: "country_detail.language.headline.comfortable"), languageName)
        case 50:
            if match.proficiency == .conversational {
                return String(format: String(localized: "country_detail.language.headline.get_by"), languageName)
            }
            return String(format: String(localized: "country_detail.language.headline.helpful"), languageName)
        default:
            if match.proficiency == .beginner {
                return String(format: String(localized: "country_detail.language.headline.practice"), languageName)
            }
            return String(localized: "country_detail.language.headline.barrier_parts")
        }
    }

    private static func detailText(
        for strongestMatch: ExactLanguageMatch,
        allMatches: [ExactLanguageMatch]
    ) -> String? {
        let practiceMatches = allMatches
            .filter { $0.code != strongestMatch.code && $0.proficiency == .beginner && $0.coverage >= 0.6 }
            .sorted { $0.coverage > $1.coverage }

        if let practice = practiceMatches.first {
            let practiceLanguage = LanguageRepository.shared.localizedDisplayName(for: practice.code)
            return String(format: String(localized: "country_detail.language.detail.practice_also"), practiceLanguage)
        }

        if strongestMatch.proficiency == .conversational && strongestMatch.coverage < 0.65 {
            return String(localized: "country_detail.language.detail.tourist_areas")
        }

        if strongestMatch.proficiency == .fluent && strongestMatch.coverage < 0.65 {
            return String(localized: "country_detail.language.detail.tourism_heavy")
        }

        return nil
    }

    private struct ScoredUserLanguage {
        let codes: Set<String>
        let proficiency: LanguageProficiency
    }

    private struct ExactLanguageMatch {
        let code: String
        let type: String
        let coverage: Double
        let proficiency: LanguageProficiency
        let compatibility: Double
    }
}

private struct CountryLanguageCompatibilityCard: View {
    let result: CountryLanguageCompatibilityResult
    let countryLanguages: [CountryLanguageCoverage]
    let weightPercentage: Int

    private var displayedCountryLanguages: [CountryLanguageCoverage] {
        countryLanguages
            .sorted {
                if $0.coverage != $1.coverage {
                    return $0.coverage > $1.coverage
                }

                return LanguageRepository.shared.localizedDisplayName(for: $0.code)
                    < LanguageRepository.shared.localizedDisplayName(for: $1.code)
            }
            .prefix(6)
            .map { $0 }
    }

    private var hiddenCountryLanguageCount: Int {
        max(0, countryLanguages.count - displayedCountryLanguages.count)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("country_detail.language.title")
                    .font(.headline)

                Spacer()

                Text(AppNumberFormatting.localizedDigits(in: String(format: String(localized: "country_detail.language.your_languages_weight_format"), locale: AppDisplayLocale.current, weightPercentage)))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 12) {
                Text(AppNumberFormatting.integerString(result.score))
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(
                        Capsule()
                            .fill(CountryScoreStyling.backgroundColor(for: result.score))
                    )
                    .overlay(
                        Capsule()
                            .stroke(CountryScoreStyling.borderColor(for: result.score), lineWidth: 1)
                    )

                VStack(alignment: .leading, spacing: 4) {
                    Text(result.headline)
                        .font(.subheadline)
                        .fontWeight(.semibold)
                        .fixedSize(horizontal: false, vertical: true)

                    if let detail = result.detail {
                        Text(detail)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if let evidenceURL = result.evidence?.url {
                Link(result.evidenceLinkLabel, destination: evidenceURL)
                    .font(.footnote.weight(.semibold))
            }

            if !displayedCountryLanguages.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Divider()
                        .padding(.vertical, 2)

                    Text(
                        CountryDetailLocalized.string(
                            "country_detail.language.spoken_title",
                            fallback: "Languages spoken here"
                        )
                    )
                        .font(.subheadline.weight(.semibold))

                    VStack(spacing: 6) {
                        ForEach(displayedCountryLanguages, id: \.self) { language in
                            CountryLanguageCoverageRow(language: language)
                        }
                    }

                    if hiddenCountryLanguageCount > 0 {
                        Text(
                            AppNumberFormatting.localizedDigits(
                                in: String(
                                    format: CountryDetailLocalized.string(
                                        "country_detail.language.spoken_more_format",
                                        fallback: "+%d more"
                                    ),
                                    locale: AppDisplayLocale.current,
                                    hiddenCountryLanguageCount
                                )
                            )
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    }
                }
                .padding(.top, 2)
            }

            Text("country_detail.language.footer")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.countryDetailCardBackground(corner: 14))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onAppear {
            CountryDetailDebugLog.message(
                "language.card.appear score=\(result.score) headline=\(result.headline) detail=\(result.detail ?? "nil") primary=\(result.primaryLanguageCode.isEmpty ? "nil" : result.primaryLanguageCode) evidence=\(result.evidence?.title ?? "nil") spoken_languages=\(countryLanguages.count) spoken_preview=[\(CountryDetailDebugLog.languageSummary(countryLanguages))]"
            )
        }
    }
}

private struct CountryLanguageCoverageRow: View {
    let language: CountryLanguageCoverage

    private var languageName: String {
        LanguageRepository.shared.localizedDisplayName(for: language.code)
    }

    private var typeLabel: String {
        switch language.type.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "official":
            return CountryDetailLocalized.string(
                "country_detail.language.type.official",
                fallback: "Official"
            )
        case "widely_spoken":
            return CountryDetailLocalized.string(
                "country_detail.language.type.widely_spoken",
                fallback: "Widely spoken"
            )
        case "regional":
            return CountryDetailLocalized.string(
                "country_detail.language.type.regional",
                fallback: "Regional"
            )
        case "minority":
            return CountryDetailLocalized.string(
                "country_detail.language.type.minority",
                fallback: "Minority"
            )
        default:
            return language.type
                .replacingOccurrences(of: "_", with: " ")
                .capitalized
        }
    }

    private var coverageText: String {
        let percent = max(0, min(100, Int((language.coverage * 100).rounded())))
        return AppNumberFormatting.localizedDigits(
            in: String(
                format: CountryDetailLocalized.string(
                    "country_detail.language.coverage_format",
                    fallback: "%d%%"
                ),
                locale: AppDisplayLocale.current,
                percent
            )
        )
    }

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(languageName)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.primary)

                Text(typeLabel)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Text(coverageText)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    Capsule()
                        .fill(Color.black.opacity(0.05))
                )
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.white.opacity(0.46))
        )
    }
}

private struct CountryLanguageCompatibilityLoadingCard: View {
    let weightPercentage: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("country_detail.language.title")
                    .font(.headline)
                    .fontWeight(.semibold)

                Spacer()

                Text(AppNumberFormatting.localizedDigits(in: String(format: String(localized: "country_detail.language.your_languages_weight_format"), locale: AppDisplayLocale.current, weightPercentage)))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 12) {
                ProgressView()
                    .controlSize(.regular)

                VStack(alignment: .leading, spacing: 4) {
                    Text(
                        CountryDetailLocalized.string(
                            "country_detail.language.loading.headline",
                            fallback: "Loading your language match"
                        )
                    )
                    .font(.subheadline.weight(.semibold))

                    Text(
                        CountryDetailLocalized.string(
                            "country_detail.language.loading.detail",
                            fallback: "Checking your saved languages against this country."
                        )
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.countryDetailCardBackground(corner: 14))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onAppear {
            CountryDetailDebugLog.message(
                "language.loading_card.appear weight=\(weightPercentage)"
            )
        }
    }
}

private struct CountryDetailLoadingView: View {
    let countryName: String

    var body: some View {
        VStack(spacing: 14) {
            Spacer()

            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.large)
                    .tint(.black)

                Text(
                    String(
                        localized: "country_detail.loading.title",
                        defaultValue: "Loading country details"
                    )
                )
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.black.opacity(0.78))

                if !countryName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(countryName)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.black.opacity(0.58))
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 18)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(.white.opacity(0.92))
                    .shadow(color: .black.opacity(0.12), radius: 14, y: 8)
            )

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 24)
        .onAppear {
            CountryDetailDebugLog.message("screen.loading.appear country=\(countryName)")
        }
    }
}

struct CountryOverviewCard: View {
    let country: Country
    var showsBoundary = true
    var allowsMapExpansion = false
    @StateObject private var viewModel = CountryOverviewDescriptionViewModel()
    @State private var showsExpandedMap = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(viewModel.displayedDescription)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .trailing, spacing: 3) {
                if allowsMapExpansion {
                    mapButton
                } else {
                    mapPreview
                }

                if showsBoundary, let source = WorldGeoJSONLoader.detailBoundary(for: country.iso2)?.attribution,
                   let creditsURL = URL(string: "https://iitslamaa.github.io/travel-adventure-finder/map-boundary-credits.html") {
                    Link(destination: creditsURL) {
                        Text(verbatim: source)
                            .font(.caption2)
                            .underline()
                    }
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.countryDetailCardBackground(corner: 14))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .task(id: country.iso2.uppercased()) {
            viewModel.load(country: country)
        }
        .onAppear {
            CountryDetailDebugLog.message(
                "overview.card.appear iso2=\(country.iso2.uppercased()) country=\(country.localizedDisplayName)"
            )
        }
        #if canImport(Translation)
        .modifier(CountryOverviewTranslationModifier(country: country, viewModel: viewModel))
        #endif
    }

    private var mapButton: some View {
        Button { showsExpandedMap = true } label: {
            mapPreview
                .overlay(alignment: .topTrailing) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                        .frame(width: 32, height: 32)
                        .background(Theme.chromeIconButtonBackground(size: 32))
                        .padding(8)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: country.localizedDisplayName + " · ") + Text("social.map.title"))
        .accessibilityHint(Text("common.show_more"))
        .accessibilityIdentifier("countryDetail.expandMap")
    }

    private var mapPreview: some View {
        CountryStaticMapView(country: country, showsBoundary: showsBoundary,
                             expansion: allowsMapExpansion ? $showsExpandedMap : nil)
            .allowsHitTesting(false)
            .frame(height: 220)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(Color.black.opacity(0.08), lineWidth: 1)
            )
    }
}

// A persistent MapKit canvas is lifted out of its postcard while it grows.
// The chrome is separate: it fades in near the end, never scales with the map.
private struct CountryExpandedMapHeader: View {
    let country: Country
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                Text(country.flagEmoji).font(.title2)
                Text(country.localizedDisplayName)
                    .font(.title2.weight(.bold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Theme.controlPaper.opacity(0.96), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .shadow(color: .black.opacity(0.10), radius: 6, x: 0, y: 2)
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.ink)
                    .frame(width: 44, height: 44)
                    .background(Theme.chromeIconButtonBackground(size: 44))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("common.close"))
            .accessibilityIdentifier("countryDetail.closeMap")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .foregroundStyle(Theme.ink)
    }
}

private final class CountryMapPreviewContainer: UIView {
    let mapView: MKMapView
    var onPreviewLayout: (() -> Void)?

    init(mapView: MKMapView) {
        self.mapView = mapView
        super.init(frame: .zero)
        clipsToBounds = true
        addSubview(mapView)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard mapView.superview === self else { return }
        let changed = mapView.frame != bounds
        mapView.frame = bounds
        if changed { onPreviewLayout?() }
    }
}

private final class CountryMapExpansionRoot: UIView {
    var onEscape: (() -> Void)?
    override func accessibilityPerformEscape() -> Bool {
        guard let onEscape else { return false }
        onEscape()
        return true
    }
}

@MainActor private final class CountryMapExpansionSurface: UIViewController {
    private let paper = UIView()
    private let header: UIHostingController<AnyView>
    private let footer: UIHostingController<AnyView>?
    let mapView: MKMapView
    var isSettled = false
    private(set) var mapDestination = CGRect.zero
    private let onClose: () -> Void

    init(country: Country, showsBoundary: Bool, mapView: MKMapView, locale: Locale, onClose: @escaping () -> Void) {
        self.mapView = mapView
        self.onClose = onClose
        header = UIHostingController(rootView: AnyView(CountryExpandedMapHeader(country: country, onClose: onClose)
            .environment(\.locale, locale).preferredColorScheme(.light)))
        if showsBoundary, let source = WorldGeoJSONLoader.detailBoundary(for: country.iso2)?.attribution,
           let url = URL(string: "https://iitslamaa.github.io/travel-adventure-finder/map-boundary-credits.html") {
            footer = UIHostingController(rootView: AnyView(
                Link(destination: url) { Text(verbatim: source).font(.caption2).underline() }
                    .foregroundStyle(Theme.ink)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Theme.controlPaper.opacity(0.94), in: Capsule())
                    .environment(\.locale, locale).preferredColorScheme(.light)))
        } else { footer = nil }
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = CountryMapExpansionRoot()
        root.onEscape = onClose
        root.backgroundColor = .clear
        root.accessibilityViewIsModal = true
        root.clipsToBounds = true
        view = root
        paper.backgroundColor = UIColor(Theme.controlPaper)
        root.addSubview(paper)
        installChrome(header)
        if let footer { installChrome(footer) }
        setProgress(0)
    }

    private func installChrome(_ host: UIHostingController<AnyView>) {
        addChild(host)
        host.safeAreaRegions = []
        host.view.backgroundColor = .clear
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bounds = view.bounds
        let safe = view.safeAreaInsets
        paper.frame = bounds
        let safeWidth = max(1, bounds.width - safe.left - safe.right)
        let headerHeight = max(60, header.sizeThatFits(in: CGSize(width: safeWidth, height: 240)).height)
        header.view.frame = CGRect(x: safe.left, y: safe.top, width: safeWidth, height: headerHeight)
        if let footer {
            // Keep the source credit separate from Apple's map logo/legal link.
            let limit = max(1, (safeWidth - 24) * 0.5)
            let size = footer.sizeThatFits(in: CGSize(width: limit, height: 120))
            let width = min(limit, size.width)
            let height = max(22, size.height)
            footer.view.frame = CGRect(x: bounds.maxX - safe.right - 12 - width,
                                       y: bounds.maxY - safe.bottom - 8 - height,
                                       width: width, height: height)
        }
        // The actual map extends under the status bar and home indicator.
        // Only the floating chrome observes the safe area.
        mapDestination = bounds
        if isSettled { mapView.frame = mapDestination }
    }

    func attachMap(at source: CGRect) {
        view.insertSubview(mapView, aboveSubview: paper)
        mapView.frame = source
        mapView.clipsToBounds = true
        mapView.layer.cornerCurve = .continuous
        mapView.layer.cornerRadius = 16
    }

    func setProgress(_ progress: CGFloat) {
        paper.alpha = progress * progress
        let chrome = max(0, (progress - 0.62) / 0.38)
        header.view.alpha = chrome
        footer?.view.alpha = chrome
        header.view.isUserInteractionEnabled = progress == 1
        footer?.view.isUserInteractionEnabled = progress == 1
        mapView.layer.cornerRadius = 16 * (1 - progress)
    }
}

// Update the actual viewport bounds on every display frame. In particular, do
// not scale a screenshot, transform the destination, or recreate the MKMapView.
@MainActor private final class CountryMapFrameTransition: NSObject {
    private var link: CADisplayLink?
    private var start: CFTimeInterval = 0
    private let duration: CFTimeInterval
    private let update: (CGFloat) -> Void
    private let completion: () -> Void

    init(duration: CFTimeInterval, update: @escaping (CGFloat) -> Void, completion: @escaping () -> Void) {
        self.duration = duration
        self.update = update
        self.completion = completion
    }

    func run() {
        start = CACurrentMediaTime()
        update(0)
        let displayLink = CADisplayLink(target: self, selector: #selector(step))
        link = displayLink
        displayLink.add(to: .main, forMode: .common)
    }

    @objc private func step() {
        let t = CGFloat(min(1, (CACurrentMediaTime() - start) / duration))
        let eased = t * t * (3 - 2 * t)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        update(eased)
        CATransaction.commit()
        if t >= 1 {
            cancel()
            completion()
        }
    }

    func cancel() {
        link?.invalidate()
        link = nil
    }

    static func interpolate(from: CGRect, to: CGRect, progress: CGFloat) -> CGRect {
        CGRect(x: from.minX + (to.minX - from.minX) * progress,
               y: from.minY + (to.minY - from.minY) * progress,
               width: from.width + (to.width - from.width) * progress,
               height: from.height + (to.height - from.height) * progress)
    }
}

#if canImport(Translation)
private struct CountryOverviewTranslationModifier: ViewModifier {
    let country: Country
    @ObservedObject var viewModel: CountryOverviewDescriptionViewModel

    @ViewBuilder
    func body(content: Content) -> some View {
        #if targetEnvironment(simulator)
        content
        #else
        if #available(iOS 18.0, *), let target = viewModel.translationTargetLanguage {
            content.translationTask(
                source: Locale.Language(identifier: "en"),
                target: target
            ) { session in
                await viewModel.translateIfNeeded(country: country, session: session)
            }
        } else {
            content
        }
        #endif
    }
}
#endif

@MainActor
private final class CountryOverviewDescriptionViewModel: ObservableObject {
    @Published private(set) var displayedDescription = ""

    private let cache = CountryOverviewTranslationCache.shared
    private var lastTranslationKey: String?

    var translationTargetLanguage: Locale.Language? {
        let language = Locale.autoupdatingCurrent.language
        guard language.languageCode?.identifier.lowercased() != "en" else { return nil }
        return language
    }

    func load(country: Country) {
        let localeIdentifier = Locale.autoupdatingCurrent.identifier

        if let bundled = CountryOverviewDescriptionStore.bundledLocalizedDescription(
            for: country,
            localeIdentifier: localeIdentifier
        ) {
            displayedDescription = bundled
            lastTranslationKey = nil
            return
        }

        guard let canonical = CountryOverviewDescriptionStore.canonicalDescription(for: country) else {
            displayedDescription = CountryOverviewDescriptionStore.description(for: country)
            lastTranslationKey = nil
            return
        }

        displayedDescription = canonical
        let cacheKey = Self.cacheKey(
            iso: country.iso2,
            localeIdentifier: localeIdentifier,
            source: canonical
        )
        lastTranslationKey = cacheKey

        Task {
            if let cached = await cache.translation(for: cacheKey) {
                await MainActor.run {
                    guard self.lastTranslationKey == cacheKey else { return }
                    self.displayedDescription = cached
                }
            }
        }
    }

    #if canImport(Translation)
    @available(iOS 18.0, *)
    func translateIfNeeded(country: Country, session: TranslationSession) async {
        let localeIdentifier = Locale.autoupdatingCurrent.identifier

        if CountryOverviewDescriptionStore.bundledLocalizedDescription(
            for: country,
            localeIdentifier: localeIdentifier
        ) != nil {
            return
        }

        guard
            let canonical = CountryOverviewDescriptionStore.canonicalDescription(for: country),
            let cacheKey = lastTranslationKey
        else {
            return
        }

        if let cached = await cache.translation(for: cacheKey) {
            guard lastTranslationKey == cacheKey else { return }
            displayedDescription = cached
            return
        }

        do {
            try await session.prepareTranslation()
            let response = try await session.translate(canonical)
            let translated = response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !translated.isEmpty else { return }

            await cache.store(translated, for: cacheKey)
            guard lastTranslationKey == cacheKey else { return }
            displayedDescription = translated
        } catch {
            return
        }
    }
    #endif

    private static func cacheKey(iso: String, localeIdentifier: String, source: String) -> String {
        let digest = SHA256.hash(data: Data(source.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return "\(iso.uppercased())|\(localeIdentifier.lowercased())|\(digest)"
    }
}

private actor CountryOverviewTranslationCache {
    static let shared = CountryOverviewTranslationCache()

    private struct CacheFile: Codable {
        var entries: [String: String]
    }

    private let fileURL: URL
    private var entries: [String: String]

    init() {
        let baseURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let directoryURL = baseURL.appendingPathComponent("CountryOverviewTranslations", isDirectory: true)
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        fileURL = directoryURL.appendingPathComponent("cache.json")

        if
            let data = try? Data(contentsOf: fileURL),
            let file = try? JSONDecoder().decode(CacheFile.self, from: data)
        {
            entries = file.entries
        } else {
            entries = [:]
        }
    }

    func translation(for key: String) -> String? {
        entries[key]
    }

    func store(_ translation: String, for key: String) {
        entries[key] = translation
        let file = CacheFile(entries: entries)
        if let data = try? JSONEncoder().encode(file) {
            try? data.write(to: fileURL, options: [.atomic])
        }
    }
}

private struct CountryStaticMapView: UIViewRepresentable {
    let country: Country
    let showsBoundary: Bool
    var expansion: Binding<Bool>? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> CountryMapPreviewContainer {
        let mapView = MKMapView()
        let config = MKStandardMapConfiguration(elevationStyle: .flat)
        mapView.preferredConfiguration = config
        mapView.mapType = .mutedStandard
        mapView.showsBuildings = false
        mapView.pointOfInterestFilter = .excludingAll
        mapView.isRotateEnabled = false
        mapView.isPitchEnabled = false
        mapView.isScrollEnabled = false
        mapView.isZoomEnabled = false
        mapView.isUserInteractionEnabled = false
        mapView.selectableMapFeatures = []
        mapView.showsCompass = false
        mapView.showsScale = false
        mapView.delegate = context.coordinator
        let preview = CountryMapPreviewContainer(mapView: mapView)
        let coordinator = context.coordinator
        preview.onPreviewLayout = { [weak coordinator, weak mapView] in
            guard let coordinator, let mapView, coordinator.surface == nil else { return }
            coordinator.fitPreview(on: mapView)
        }
        return preview
    }

    func updateUIView(_ preview: CountryMapPreviewContainer, context: Context) {
        let coordinator = context.coordinator
        let mapView = preview.mapView
        let iso = country.iso2.uppercased()
        if coordinator.currentISO != iso {
            coordinator.restorePreview()
            coordinator.currentISO = iso
            let overlays = CountryMapRegionResolver.overlays(for: iso)
            mapView.removeOverlays(mapView.overlays)
            if showsBoundary, WorldGeoJSONLoader.hasReliableCloseUpBoundary(for: iso) {
                mapView.addOverlays(overlays)
            }
            coordinator.fitPreview(on: mapView)
        }
        guard let expansion, expansion.wrappedValue, coordinator.surface == nil else { return }
        // Never mutate a UIKit hierarchy inside a SwiftUI update pass.
        DispatchQueue.main.async { [weak coordinator, weak preview] in
            guard let coordinator, let preview, expansion.wrappedValue, coordinator.surface == nil else { return }
            coordinator.expand(preview: preview, country: country, showsBoundary: showsBoundary,
                               expansion: expansion, locale: locale, reduceMotion: reduceMotion)
        }
    }

    static func dismantleUIView(_ preview: CountryMapPreviewContainer, coordinator: Coordinator) {
        coordinator.restorePreview()
        preview.mapView.delegate = nil
    }

    private final class IslandLocator: MKPointAnnotation {}

    @MainActor final class Coordinator: NSObject, MKMapViewDelegate {
        var currentISO: String?
        fileprivate var surface: CountryMapExpansionSurface?
        private weak var preview: CountryMapPreviewContainer?
        private var transition: CountryMapFrameTransition?
        private var expansion: Binding<Bool>?
        private var reduceMotion = false
        private var isClosing = false
        private var previewCamera: MKMapCamera?
        private var locatorCoordinates: [CLLocationCoordinate2D] = []

        func fitPreview(on mapView: MKMapView) {
            guard let iso = currentISO, mapView.bounds.width > 0, mapView.bounds.height > 0 else { return }
            if let override = CountryMapRegionResolver.regionOverride(for: iso) {
                mapView.setRegion(override, animated: false)
            } else if let rect = CountryMapRegionResolver.fittedRect(for: iso, overlays: CountryMapRegionResolver.overlays(for: iso)) {
                mapView.setVisibleMapRect(rect, edgePadding: UIEdgeInsets(top: 28, left: 28, bottom: 28, right: 28), animated: false)
            }
            updateIslandLocators(on: mapView)
        }

        func expand(preview: CountryMapPreviewContainer, country: Country, showsBoundary: Bool,
                    expansion: Binding<Bool>, locale: Locale, reduceMotion: Bool) {
            guard surface == nil, let window = preview.window, let parent = window.rootViewController,
                  preview.bounds.width > 0, preview.bounds.height > 0 else {
                expansion.wrappedValue = false
                return
            }
            self.preview = preview
            self.expansion = expansion
            self.reduceMotion = reduceMotion
            let mapView = preview.mapView
            previewCamera = mapView.camera.copy() as? MKMapCamera
            let source = preview.convert(preview.bounds, to: window)
            let surface = CountryMapExpansionSurface(country: country, showsBoundary: showsBoundary,
                mapView: mapView, locale: locale, onClose: { [weak self] in self?.close() })
            // A nonanimated over-full-screen presentation gives the transparent
            // canvas a supported UIKit hierarchy without a modal slide/zoom.
            // Our existing frame animation is the only visible transition.
            var presenter = parent
            while let presented = presenter.presentedViewController { presenter = presented }
            guard !presenter.isBeingPresented, !presenter.isBeingDismissed,
                  presenter.viewIfLoaded?.window === window else {
                self.expansion = nil
                previewCamera = nil
                expansion.wrappedValue = false
                return
            }
            self.surface = surface
            surface.modalPresentationStyle = .overFullScreen
            surface.isModalInPresentation = true
            presenter.present(surface, animated: false) { [weak self, weak surface, weak preview, weak window] in
                guard let surface else { return }
                guard let self, self.surface === surface, let preview, let window,
                      preview.window === window else {
                    surface.dismiss(animated: false)
                    return
                }
                surface.view.setNeedsLayout()
                surface.view.layoutIfNeeded()
                let anchor = surface.view.convert(source, from: window)
                surface.attachMap(at: anchor)
                mapView.accessibilityIdentifier = "countryDetail.expandedMap"
                self.animate(opening: true, anchor: anchor, surface: surface) { [weak self, weak surface] in
                    guard let self, let surface else { return }
                    surface.isSettled = true
                    // No second country fit: the same camera and map grew with the viewport.
                    self.enableInteractiveCamera(on: surface.mapView)
                    UIAccessibility.post(notification: .screenChanged, argument: nil)
                }
            }
        }

        private func animate(opening: Bool, anchor: CGRect, surface: CountryMapExpansionSurface,
                             completion: @escaping () -> Void) {
            transition?.cancel()
            let startingFrame = surface.mapView.frame
            let apply: (CGFloat) -> Void = { [weak surface] p in
                guard let surface else { return }
                surface.mapView.frame = CountryMapFrameTransition.interpolate(from: startingFrame,
                    to: opening ? surface.mapDestination : anchor, progress: p)
                surface.setProgress(opening ? p : 1 - p)
                surface.mapView.layoutIfNeeded()
            }
            if reduceMotion {
                apply(1)
                completion()
            } else {
                let animation = CountryMapFrameTransition(duration: opening ? 0.25 : 0.32, update: apply, completion: completion)
                transition = animation
                animation.run()
            }
        }

        private func close() {
            guard !isClosing, let surface, let preview, let window = preview.window else { return }
            isClosing = true
            surface.isSettled = false
            let mapView = surface.mapView
            mapView.isUserInteractionEnabled = false
            mapView.isScrollEnabled = false
            mapView.isZoomEnabled = false
            mapView.setCameraBoundary(nil, animated: false)
            mapView.setCameraZoomRange(nil, animated: false)
            if let previewCamera { mapView.setCamera(previewCamera, animated: !reduceMotion) }
            let anchor = surface.view.convert(preview.convert(preview.bounds, to: window), from: window)
            animate(opening: false, anchor: anchor, surface: surface) { [weak self] in
                guard let self else { return }
                let binding = self.expansion
                self.restorePreview()
                binding?.wrappedValue = false
                UIAccessibility.post(notification: .screenChanged, argument: nil)
            }
        }

        func restorePreview() {
            transition?.cancel()
            transition = nil
            guard let surface else { return }
            let mapView = surface.mapView
            mapView.isUserInteractionEnabled = false
            mapView.isScrollEnabled = false
            mapView.isZoomEnabled = false
            mapView.setCameraBoundary(nil, animated: false)
            mapView.setCameraZoomRange(nil, animated: false)
            mapView.accessibilityIdentifier = nil
            mapView.layer.cornerRadius = 0
            if let preview {
                preview.addSubview(mapView)
                mapView.frame = preview.bounds
                fitPreview(on: mapView)
            } else { mapView.removeFromSuperview() }
            self.surface = nil
            if !surface.isBeingPresented { surface.dismiss(animated: false) }
            expansion = nil
            previewCamera = nil
            isClosing = false
        }

        func enableInteractiveCamera(on mapView: MKMapView) {
            guard let iso = currentISO, mapView.bounds.width > 0, mapView.bounds.height > 0,
                  CountryMapRegionResolver.regionOverride(for: iso) != nil ||
                  CountryMapRegionResolver.fittedRect(for: iso, overlays: CountryMapRegionResolver.overlays(for: iso)) != nil else { return }
            mapView.isUserInteractionEnabled = true
            mapView.isScrollEnabled = true
            mapView.isZoomEnabled = true
            let fit = mapView.region
            let initialDistance = mapView.camera.centerCoordinateDistance
            if initialDistance.isFinite, initialDistance > 0 {
                let minDistance = min(initialDistance, max(30, min(2_000, initialDistance * 0.035)))
                mapView.setCameraZoomRange(MKMapView.CameraZoomRange(minCenterCoordinateDistance: minDistance,
                                                                  maxCenterCoordinateDistance: initialDistance * 1.6), animated: false)
            }
            let latLimit = max(0.0001, 2 * (90 - abs(fit.center.latitude)))
            let limit = MKCoordinateRegion(center: fit.center, span: MKCoordinateSpan(
                latitudeDelta: min(latLimit, min(170, max(0.002, fit.span.latitudeDelta * 1.4))),
                longitudeDelta: min(359, max(0.002, fit.span.longitudeDelta * 1.4))
            ))
            if let boundary = MKMapView.CameraBoundary(coordinateRegion: limit) {
                mapView.setCameraBoundary(boundary, animated: false)
            } else if let boundary = MKMapView.CameraBoundary(mapRect: mapView.visibleMapRect) {
                mapView.setCameraBoundary(boundary, animated: false)
            } else {
                // Fail closed rather than allow a global country browser.
                mapView.isScrollEnabled = false
            }
            updateIslandLocators(on: mapView)
        }

        // These two territories are so widely scattered that some genuine
        // island polygons are smaller than a screen point in the overview.
        // Show a tiny locator dot, not a larger (and misleading) land fill.
        func updateIslandLocators(on mapView: MKMapView) {
            var coordinates: [CLLocationCoordinate2D] = []
            let viewport = mapView.visibleMapRect
            if ["UM", "KI"].contains(currentISO ?? ""),
               mapView.bounds.width > 0, mapView.bounds.height > 0,
               viewport.width > 0, viewport.height > 0 {
                var placed: [CGPoint] = []
                for case let polygon as MKPolygon in mapView.overlays {
                    let rect = polygon.boundingMapRect
                    let width = rect.width / viewport.width * mapView.bounds.width
                    let height = rect.height / viewport.height * mapView.bounds.height
                    guard max(width, height) < 5 else { continue }
                    let coordinate = polygon.coordinate
                    let point = mapView.convert(coordinate, toPointTo: mapView)
                    guard mapView.bounds.insetBy(dx: 5, dy: 5).contains(point),
                          !placed.contains(where: { hypot($0.x - point.x, $0.y - point.y) < 10 })
                    else { continue }
                    coordinates.append(coordinate)
                    placed.append(point)
                }
            }
            guard coordinates.count != locatorCoordinates.count ||
                !zip(coordinates, locatorCoordinates).allSatisfy({
                    $0.0.latitude == $0.1.latitude && $0.0.longitude == $0.1.longitude
                }) else { return }
            locatorCoordinates = coordinates
            mapView.removeAnnotations(mapView.annotations.compactMap { $0 as? IslandLocator })
            let annotations = coordinates.map { coordinate in
                let locator = IslandLocator()
                locator.coordinate = coordinate
                return locator
            }
            mapView.addAnnotations(annotations)
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            updateIslandLocators(on: mapView)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard annotation is IslandLocator else { return nil }
            let id = "detail-island-locator"
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: id)
                ?? MKAnnotationView(annotation: annotation, reuseIdentifier: id)
            view.annotation = annotation
            view.frame.size = CGSize(width: 8, height: 8)
            view.backgroundColor = UIColor(red: 1.0, green: 0.45, blue: 0.0, alpha: 0.95)
            view.layer.cornerRadius = 4
            view.layer.borderColor = UIColor.white.cgColor
            view.layer.borderWidth = 1
            view.canShowCallout = false
            view.isEnabled = false
            view.collisionMode = .circle
            view.displayPriority = .required
            return view
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            let renderer: MKOverlayPathRenderer
            if let polygon = overlay as? MKPolygon {
                // Draw each detail island/landmass separately, keeping its
                // interior rings. Avoid a dense multi-polygon fill path at
                // the high zoom of a small country preview.
                renderer = MKPolygonRenderer(polygon: polygon)
            } else if let polygon = overlay as? CountryPolygon {
                // Unchanged legacy renderer for countries using the
                // existing generalized outline.
                renderer = MKMultiPolygonRenderer(overlay: polygon)
            } else {
                return MKOverlayRenderer(overlay: overlay)
            }
            renderer.fillColor = UIColor(red: 1.0, green: 0.82, blue: 0.0, alpha: 0.32)
            renderer.strokeColor = UIColor(red: 1.0, green: 0.45, blue: 0.0, alpha: 0.92)
            renderer.lineWidth = 1.6
            renderer.lineJoin = .round
            renderer.lineCap = .round
            return renderer
        }
    }
}

enum CountryMapRegionResolver {
    private static let fullDetailOverlayISOs: Set<String> = ["AD"]

    static func overlays(for iso: String) -> [MKOverlay] {
        // Prefer the precision appropriate for this compact preview. When
        // there is no safe detail override, preserve the exact old behavior,
        // including the existing Andorra and Albania rendering workarounds.
        if let detail = WorldGeoJSONLoader.detailBoundary(for: iso) {
            return detail.polygons
        }

        // The full-resolution world dataset produced a broken partial fill
        // in a few detail cards (notably Albania); do not switch every
        // remaining country to that expensive world-wide geometry.
        let polygons = fullDetailOverlayISOs.contains(iso)
            ? WorldGeoJSONLoader.loadPolygons(selectedIso: iso)
            : WorldGeoJSONLoader.loadPolygons()

        return polygons
            .filter { $0.isoCode?.uppercased() == iso }
    }

    static func fittedRect(for iso: String, overlays: [MKOverlay]) -> MKMapRect? {
        if let focus = WorldGeoJSONLoader.detailBoundary(for: iso)?.previewRect {
            return focus
        }
        let polygons: [MKPolygon] = overlays.flatMap { overlay in
            if let polygon = overlay as? MKPolygon { return [polygon] }
            if let multi = overlay as? MKMultiPolygon { return multi.polygons }
            return []
        }
        // For these two countries preserve the familiar mainland/metropolitan
        // preview instead of zooming out across distant possessions. Fit the
        // real land extent with padding (no hard-coded, clipping span).
        let focused: [MKPolygon]
        switch iso {
        case "FR":
            focused = polygons.filter {
                (-10.0...15.0).contains($0.coordinate.longitude) &&
                (35.0...55.0).contains($0.coordinate.latitude)
            }
        case "US":
            focused = polygons.filter {
                (-135.0 ... -60.0).contains($0.coordinate.longitude) &&
                (23.0...51.0).contains($0.coordinate.latitude)
            }
        default:
            focused = polygons
        }
        guard !focused.isEmpty else { return nil }
        // Some territories straddle the international date line. Unwrap
        // individual landmasses around the country's natural central
        // meridian before taking the union; never fit an almost-global rect
        // for two islands that are actually close together.
        let meridian: Double?
        switch iso {
        case "NZ": meridian = 175
        case "FJ": meridian = 180
        case "RU": meridian = 100
        default: meridian = nil
        }
        let rects = focused.map { polygon -> MKMapRect in
            let rect = polygon.boundingMapRect
            guard let meridian else { return rect }
            let center = MKMapPoint(CLLocationCoordinate2D(latitude: 0, longitude: meridian)).x
            let worldWidth = MKMapRect.world.width
            var x = rect.origin.x
            let midpoint = rect.midX
            if midpoint - center > worldWidth / 2 { x -= worldWidth }
            if center - midpoint > worldWidth / 2 { x += worldWidth }
            return MKMapRect(x: x, y: rect.origin.y, width: rect.width, height: rect.height)
        }
        return rects.dropFirst().reduce(rects[0]) { $0.union($1) }
    }

    static func regionOverride(for iso: String) -> MKCoordinateRegion? {
        // Retain intentional geographic focus only for widely separated
        // island groups. All other countries fit the actual geometry with
        // edge padding, so their coastline cannot be cut by a fixed span.
        switch iso {
        case "BQ":
            return MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: 12.18, longitude: -68.25),
                span: MKCoordinateSpan(latitudeDelta: 0.6, longitudeDelta: 0.6)
            )
        case "AS":
            return MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: -14.27, longitude: -170.70),
                span: MKCoordinateSpan(latitudeDelta: 3.0, longitudeDelta: 3.0)
            )
        case "KI":
            return MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: -3.5, longitude: -168.0),
                span: MKCoordinateSpan(latitudeDelta: 22.0, longitudeDelta: 46.0)
            )
        case "SH":
            return MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: -15.96, longitude: -5.72),
                span: MKCoordinateSpan(latitudeDelta: 2.5, longitudeDelta: 2.5)
            )
        case "TF":
            return MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: -49.3, longitude: 69.2),
                span: MKCoordinateSpan(latitudeDelta: 8.0, longitudeDelta: 8.0)
            )
        case "UM":
            return MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: 13.0, longitude: -170.0),
                span: MKCoordinateSpan(latitudeDelta: 35.0, longitudeDelta: 55.0)
            )
        default:
            return nil
        }
    }
}
