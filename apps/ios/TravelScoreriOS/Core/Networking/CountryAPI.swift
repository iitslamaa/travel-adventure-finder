//
//  CountryAPI.swift
//  TravelScoreriOS
//
//  Created by Lama Yassine on 11/11/25.
//

import Foundation

private enum CountryAPIDebugLog {
    static func message(_ text: @autoclosure () -> String) {
        #if DEBUG
        guard ProcessInfo.processInfo.arguments.contains("-TravelAFVerbosePerformanceLogging") else { return }
        print("[CountryAPI] \(text())")
        #endif
    }
}

enum CountryAPI {
    static let baseURL = APIConfig.baseURL
    static var countriesURL: URL {
        baseURL.appendingPathComponent("api/countries")
    }
    // This catalog is public. Native personalization is applied locally.
    private static var publicCountriesURL: URL {
        var components = URLComponents(url: countriesURL, resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "public", value: "1")]
        return components?.url ?? countriesURL
    }
    private static let cacheLock = NSLock()
    private static var memoryCachedCountries: [Country]?
    private static var inFlightRefreshTask: Task<[Country], Error>?
    // Non-destructive simulator QA: mimic a missing catalog and unavailable
    // server without deleting the signed-in user's data or touching caches.
    private static var simulatesColdOfflineCatalog: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-TravelAFTestColdOfflineCatalog")
        #else
        false
        #endif
    }
    private static let requestTimeout: TimeInterval = 20
    private static let resourceTimeout: TimeInterval = 30
    private static let networkSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    private struct CountriesResponsePayload {
        let data: Data?
        let etag: String?
    }

    static func fetchCountries(includingRestrictedTerritories: Bool = false) async throws -> [Country] {
        let startedAt = Date()
        do {
            let countries = try await sharedFetchCountries()
            CountryAPIDebugLog.message(
                "fetchCountries source=remote count=\(countries.count) duration=\(Int(Date().timeIntervalSince(startedAt) * 1000))ms"
            )
            return visibleCountries(countries, includingRestrictedTerritories: includingRestrictedTerritories)
        } catch {
            if let cached = loadCachedCountries(includingRestrictedTerritories: includingRestrictedTerritories), !cached.isEmpty {
                CountryAPIDebugLog.message(
                    "fetchCountries source=cache-fallback count=\(cached.count) duration=\(Int(Date().timeIntervalSince(startedAt) * 1000))ms error=\(error.localizedDescription)"
                )
                return cached
            }
            CountryAPIDebugLog.message(
                "fetchCountries failed duration=\(Int(Date().timeIntervalSince(startedAt) * 1000))ms error=\(error.localizedDescription)"
            )
            throw error
        }
    }
}

// MARK: - Local-first cache + refresh-on-open (with cooldown)

extension CountryAPI {

    /// Immediately available on a fresh install, even with no internet or session.
    /// Never persist the bundled preview as a successful server response.
    static func loadCachedCountries(includingRestrictedTerritories: Bool = false) -> [Country]? {
        (loadServerCachedCountries() ?? bundledCountries).map {
            visibleCountries($0, includingRestrictedTerritories: includingRestrictedTerritories)
        }
    }

    // The separate geography collection is always available, even offline.
    static var restrictedTerritories: [Country] {
        (bundledCountries ?? []).filter { RestrictedTerritoryCatalog.contains($0.id) }
    }

    private static func visibleCountries(_ countries: [Country], includingRestrictedTerritories: Bool) -> [Country] {
        includingRestrictedTerritories ? countries : RestrictedTerritoryCatalog.regularCountries(countries)
    }

    private static let bundledCountries: [Country]? = {
        guard let url = Bundle.main.url(forResource: "country_bootstrap", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let countries = try? decodeCountries(from: data, bootstrap: true),
              isUsableCatalog(countries) else { return nil }
        return countries
    }()

    private static func loadServerCachedCountries() -> [Country]? {
        guard !simulatesColdOfflineCatalog else { return nil }
        if let cached = withCacheLock({ memoryCachedCountries }) { return cached }
        guard let data = CountriesCache.loadData(),
              let countries = try? decodeCountries(from: data),
              isUsableCatalog(countries) else { return nil }
        updateMemoryCache(with: countries)
        return countries
    }

    // A names-only/lite/empty response or an upstream partial failure must
    // never replace a working catalog. Allow small legitimate coverage changes.
    static func isUsableCatalog(_ countries: [Country]) -> Bool {
        let ids = Set(countries.map(\.id))
        guard countries.count >= 240, ids.count == countries.count,
              countries.allSatisfy({ $0.id.count == 2 && !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        else { return false }
        let complete = countries.filter {
            $0.score != nil && !($0.seasonalityBestMonths?.isEmpty ?? true) && $0.affordabilityScore != nil
        }.count
        return complete * 100 >= countries.count * 95
    }

    /// Refreshes countries from the API unless we refreshed recently.
    /// - Parameter minInterval: Minimum seconds between refreshes (default: 60)
    /// - Returns: Fresh countries if refreshed, or nil if skipped/failed.
    static func refreshCountriesIfNeeded(minInterval: TimeInterval = 60, includingRestrictedTerritories: Bool = false) async -> [Country]? {
        let startedAt = Date()
        let now = Date().timeIntervalSince1970
        let last = UserDefaults.standard.double(forKey: CountriesCache.lastRefreshKey)

        if last > 0, (now - last) < minInterval, loadServerCachedCountries() != nil {
            CountryAPIDebugLog.message(
                "refreshCountriesIfNeeded skipped reason=cooldown age=\(Int(now - last))s minInterval=\(Int(minInterval))s duration=\(Int(Date().timeIntervalSince(startedAt) * 1000))ms"
            )
            return nil
        }

        do {
            let countries = try await sharedFetchCountries()
            CountryAPIDebugLog.message(
                "refreshCountriesIfNeeded applied source=remote count=\(countries.count) duration=\(Int(Date().timeIntervalSince(startedAt) * 1000))ms"
            )
            return visibleCountries(countries, includingRestrictedTerritories: includingRestrictedTerritories)
        } catch {
            if let cached = loadCachedCountries(includingRestrictedTerritories: includingRestrictedTerritories),
               !cached.isEmpty {
                return cached
            }
            CountryAPIDebugLog.message("refreshCountriesIfNeeded failed: \(error.localizedDescription)")
            return nil
        }
    }

    // The check and insertion occur under the same lock. Initial list loads,
    // detail requests and background refreshes share a single request.
    private static func sharedFetchCountries() async throws -> [Country] {
        if simulatesColdOfflineCatalog { throw URLError(.notConnectedToInternet) }
        let task = withCacheLock { () -> Task<[Country], Error> in
            if let existing = inFlightRefreshTask { return existing }
            let created = Task<[Country], Error> {
                defer { withCacheLock { inFlightRefreshTask = nil } }
                return try await fetchAndCacheCountries()
            }
            inFlightRefreshTask = created
            return created
        }
        return try await task.value
    }

    // MARK: - Private helpers

    private static func withCacheLock<T>(_ work: () -> T) -> T {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return work()
    }

    private static func updateMemoryCache(with countries: [Country]) {
        withCacheLock {
            memoryCachedCountries = countries
        }
    }

    private static func fetchAndCacheCountries(refreshedAt: TimeInterval = Date().timeIntervalSince1970) async throws -> [Country] {
        // A validator is only meaningful with a decoded, usable server cache.
        let cached = loadServerCachedCountries()
        var response = try await fetchCountriesData(allowConditional: cached != nil)
        if response.data == nil && cached == nil {
            response = try await fetchCountriesData(allowConditional: false)
        }
        let countries: [Country]
        if let data = response.data {
            countries = try decodeCountries(from: data)
            guard isUsableCatalog(countries) else { throw URLError(.cannotDecodeContentData) }
            // The ETag must describe the data actually on disk. If persistence
            // fails, clear it so the next launch won't validate an older file.
            let saved = CountriesCache.saveData(data)
            CountriesCache.saveETag(saved ? response.etag : nil)
            updateMemoryCache(with: countries)
        } else {
            guard let cached else { throw URLError(.badServerResponse) }
            countries = cached
            CountriesCache.saveETag(response.etag)
        }
        UserDefaults.standard.set(refreshedAt, forKey: CountriesCache.lastRefreshKey)
        return countries
    }

    static func decodeCountries(from data: Data, bootstrap: Bool = false) throws -> [Country] {
        let decoder = JSONDecoder()

        struct CountriesEnvelope: Decodable {
            let countries: [CountryDTO]
        }

        let dtos: [CountryDTO]
        do {
            dtos = try decoder.decode([CountryDTO].self, from: data)
        } catch {
            do {
                let env = try decoder.decode(CountriesEnvelope.self, from: data)
                dtos = env.countries
            } catch {
                #if DEBUG
                let body = String(data: data, encoding: .utf8) ?? "<non-utf8>"
                _ = body
                #endif
                throw error
            }
        }

        let bootstrapCurrencies = bootstrap ? [:] : Dictionary(
            (bundledCountries ?? []).compactMap { country in country.currencyCode.map { (country.id, $0) } },
            uniquingKeysWith: { first, _ in first }
        )
        let countries = dtos.map { dto in
            let country = Country(
                iso2: dto.iso2.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
                name: dto.name,
                score: dto.score,
                region: dto.region,
                subregion: dto.subregion,
                currencyCode: dto.currencyCode ?? bootstrapCurrencies[dto.iso2.uppercased()],
                advisoryScore: dto.advisoryScore,
                // Keep the already-decoded live source for the on-demand drawer.
                advisorySummary: bootstrap ? nil : dto.advisorySummary,
                advisoryUpdatedAt: dto.advisoryUpdatedAt,
                advisoryUrl: dto.advisoryUrl,
                seasonalityScore: dto.seasonalityScore,
                seasonalityLabel: dto.seasonalityLabel,
                seasonalityBestMonths: dto.seasonalityBestMonths,
                seasonalityShoulderMonths: dto.seasonalityShoulderMonths,
                seasonalityGoodMonths: dto.seasonalityGoodMonths,
                seasonalityAvoidMonths: dto.seasonalityAvoidMonths,
                seasonalityNotes: dto.seasonalityNotes,
                visaEaseScore: dto.visaEaseScore,
                visaType: dto.visaType,
                visaAllowedDays: dto.visaAllowedDays,
                visaFeeUsd: dto.visaFeeUsd,
                visaNotes: dto.visaNotes,
                visaSourceUrl: dto.visaSourceUrl,
                dailySpendTotalUsd: dto.dailySpendTotalUsd,
                dailySpendHotelUsd: dto.dailySpendHotelUsd,
                dailySpendHostelUsd: dto.dailySpendHostelUsd,
                dailySpendFoodUsd: dto.dailySpendFoodUsd,
                dailySpendActivitiesUsd: dto.dailySpendActivitiesUsd,
                affordabilityCategory: dto.affordabilityCategory,
                affordabilityScore: dto.affordabilityScore,
                affordabilityBand: dto.affordabilityBand,
                affordabilityExplanation: nil,
                languageCompatibilityScore: dto.languageCompatibilityScore,
                isBootstrapPreview: bootstrap
            )
            if bootstrap {
                return country.applyingOverallScore(using: .default, selectedMonth: Calendar.current.component(.month, from: Date()))
            }
            return country
        }
        return countries
    }

    private static func fetchCountriesData(allowConditional: Bool) async throws -> CountriesResponsePayload {
        let startedAt = Date()
        var request = URLRequest(url: publicCountriesURL)
        request.httpMethod = "GET"
        request.timeoutInterval = requestTimeout
        if allowConditional, let etag = CountriesCache.loadETag(), !etag.isEmpty {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }

        let (data, resp) = try await networkSession.data(for: request)
        guard let http = resp as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        if http.statusCode == 304 {
            let etag = http.value(forHTTPHeaderField: "ETag") ?? CountriesCache.loadETag()
            CountryAPIDebugLog.message("fetchCountriesData status=304 (validated cache)")
            return CountriesResponsePayload(data: nil, etag: etag)
        }

        if !(200..<300).contains(http.statusCode) {
            #if DEBUG
            if let body = String(data: data, encoding: .utf8) {
                _ = body
            }
            #endif
            throw URLError(.badServerResponse)
        }
        let etag = http.value(forHTTPHeaderField: "ETag")
        CountryAPIDebugLog.message(
            "fetchCountriesData status=\(http.statusCode) bytes=\(data.count) duration=\(Int(Date().timeIntervalSince(startedAt) * 1000))ms"
        )
        return CountriesResponsePayload(data: data, etag: etag)
    }

    private enum CountriesCache {
        static let lastRefreshKey = "countries_last_refresh_ts_v3"
        private static let etagKey = "countries_cache_etag_v2"
        private static let fileName = "countries_cache_v5.json"
        private static let legacyFileNames = [
            "countries_cache_v4.json",
            "countries_cache_v3.json"
        ]

        private static var cacheURL: URL {
            cacheURL(for: fileName)
        }

        private static func cacheURL(for fileName: String) -> URL {
            let fm = FileManager.default
            let dir = (try? fm.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )) ?? fm.temporaryDirectory
            return dir.appendingPathComponent(fileName)
        }

        @discardableResult
        static func saveData(_ data: Data) -> Bool {
            do {
                try data.write(to: cacheURL, options: [.atomic])
                return true
            } catch {
                return false
            }
        }

        static func loadData() -> Data? {
            if let data = try? Data(contentsOf: cacheURL) {
                return data
            }

            for legacyFileName in legacyFileNames {
                let legacyURL = cacheURL(for: legacyFileName)
                if let data = try? Data(contentsOf: legacyURL) {
                    saveData(data)
                    return data
                }
            }

            return nil
        }

        static func saveETag(_ etag: String?) {
            UserDefaults.standard.set(etag, forKey: etagKey)
        }

        static func loadETag() -> String? {
            UserDefaults.standard.string(forKey: etagKey)
        }
    }

}
