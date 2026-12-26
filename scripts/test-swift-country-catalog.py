#!/usr/bin/env python3
"""Execute the actual native country decoder/validation/scoring against the bundled catalog."""
import json
import subprocess
import tempfile
from pathlib import Path

root = Path(__file__).resolve().parents[1]
ios = root / "apps/ios/TravelScoreriOS"
bundle = ios / "App/Resources/country_bootstrap.json"
source = json.loads(bundle.read_text())
seeds = json.loads((root / "apps/web/data/seeds/countries.json").read_text())
assert {r["iso2"] for r in source} == {r["iso2"] for r in seeds}
assert len(source) == len({r["iso2"] for r in source}) == 250
assert all("advisory" not in r and not any(k.startswith(("visa", "advisory", "language")) for k in r["facts"]) for r in source)
strings = json.loads((ios / "App/Resources/Localizable.xcstrings").read_text())["strings"]
assert set(strings["country_data.preview"]["localizations"]) == set(strings["common.loading"]["localizations"])
for key in ["title", "summary", "explanation", "saved_note"]:
    assert set(strings["more.remote_territories." + key]["localizations"]) == set(strings["common.loading"]["localizations"])

# Only UI/localization dependencies are stubbed; the decoding, validation,
# score calculation, DTO, and API file are the production Swift source.
stubs = """
import Foundation
enum AppDisplayLocale { static let current = Locale(identifier: "en_US_POSIX") }
enum AppCurrencyCatalog { static func normalizedCode(_ code: String?) -> String? { code } }
enum CountryOverviewDescriptionStore { static func description(for country: Country) -> String { country.name } }
enum CountryTextHelpers { static let currentLanguageCode = "en" }
struct ExchangeRateSnapshot {}
enum CurrencyPreferenceStore {
    static func persistedDefaultCurrencyCode() -> String { "USD" }
    static func persistedExchangeRateSnapshot() -> ExchangeRateSnapshot? { nil }
}
enum CurrencyConversion {
    static func displayFromUSD(_ amount: Double, to code: String, snapshot: ExchangeRateSnapshot?) -> (amount: Double, currencyCode: String) { (amount, "USD") }
}
enum AppCurrencyFormatter {
    static func string(amount: Double, currencyCode: String, locale: Locale, maximumFractionDigits: Int, minimumFractionDigits: Int) -> String { "\\(currencyCode) \\(amount)" }
}
"""
test = r'''
import Foundation
@main struct CatalogTests {
    static func main() async throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        let countries = try CountryAPI.decodeCountries(from: data, bootstrap: true)
        precondition(CountryAPI.isUsableCatalog(countries))
        precondition(countries.count == 250)
        let regular = CountryAPI.loadCachedCountries()!
        let full = CountryAPI.loadCachedCountries(includingRestrictedTerritories: true)!
        let archived = CountryAPI.restrictedTerritories
        precondition(regular.count == 245 && full.count == 250)
        precondition(Set(archived.map(\.id)) == Set(["BV", "HM", "IO", "TF", "UM"]))
        precondition(Set(regular.map(\.id)).isDisjoint(with: RestrictedTerritoryCatalog.ids))
        precondition(Set(regular.map(\.id)).union(archived.map(\.id)) == Set(full.map(\.id)))
        let historical: Set<String> = ["NZ", "BV", "UM"]
        precondition(RestrictedTerritoryCatalog.regularIDs(historical) == Set(["NZ"]))
        precondition(historical == Set(["NZ", "BV", "UM"]))
        precondition(RestrictedTerritoryCatalog.contains(" bv "))
        print("PASS: regular catalog 245; five offline geography cards; full 250 and saved identities preserved.")
        let offlineRefresh = await CountryAPI.refreshCountriesIfNeeded(minInterval: 0)
        let offlineFull = await CountryAPI.refreshCountriesIfNeeded(minInterval: 0, includingRestrictedTerritories: true)
        let offlineFetch = try await CountryAPI.fetchCountries()
        precondition(offlineRefresh?.count == 245 && offlineFull?.count == 250 && offlineFetch.count == 245)
        print("PASS: offline refresh and fetch never reintroduce restricted countries.")
        for country in countries {
            precondition(country.isBootstrapPreview)
            precondition(country.advisoryScore == nil && country.visaEaseScore == nil && country.languageCompatibilityScore == nil)
            precondition(country.affordabilityScore != nil && country.score != nil && country.seasonalityScore != nil)
            for month in 1...12 {
                precondition(country.resolvedSeasonalityScore(for: month) != nil)
                precondition(country.recalculatedScore(using: .default, selectedMonth: month) != nil)
            }
        }
        let nz = countries.first { $0.id == "NZ" }!
        precondition(nz.currencyCode == "NZD" && nz.resolvedSeasonalityScore(for: 12) == 100)
        // Updating a passport must neither lose the local currency nor retain
        // a fee, notes, or stay limit from the previously selected passport.
        let us = nz.applyingVisa(visaEaseScore: 100, visaType: "visa_free", visaAllowedDays: 90,
            visaFeeUsd: 25, visaNotes: "US", visaSourceUrl: nil, visaPassportCode: "US",
            visaPassportLabel: "US", visaRecommendedPassportLabel: "US")
        let lb = us.applyingVisa(visaEaseScore: 25, visaType: "visa_required", visaAllowedDays: nil,
            visaFeeUsd: nil, visaNotes: nil, visaSourceUrl: nil, visaPassportCode: "LB",
            visaPassportLabel: "LB", visaRecommendedPassportLabel: nil)
        precondition(lb.currencyCode == "NZD" && lb.seasonalityBestMonths == nz.seasonalityBestMonths)
        precondition(lb.visaAllowedDays == nil && lb.visaFeeUsd == nil && lb.visaNotes == nil)
        precondition(lb.visaPassportCode == "LB" && lb.visaEaseScore == 25)
        precondition(lb.removingVisa().visaEaseScore == nil && lb.removingVisa().visaPassportCode == nil)
        let languageWeights = ScoreWeights(affordability: 0, visa: 0, advisory: 0, seasonality: 0, language: 1)
        precondition(lb.applyingLanguageScore(100).recalculatedScore(using: languageWeights) == 100)
        precondition(lb.applyingLanguageScore(0).recalculatedScore(using: languageWeights) == 0)
        precondition(lb.applyingLanguageScore(100).applyingLanguageScore(nil).recalculatedScore(using: languageWeights) == nil)
        print("PASS: passport swaps preserve currency and erase previous visa metadata; language contributes to weighted score.")
        precondition(!CountryAPI.isUsableCatalog([]))
        precondition(!CountryAPI.isUsableCatalog(Array(countries.prefix(5))))
        precondition(!CountryAPI.isUsableCatalog(countries + [nz]))
        let namesOnly = countries.map { Country(iso2: $0.id, name: $0.name, score: nil) }
        precondition(!CountryAPI.isUsableCatalog(namesOnly))
        let malformed = Data(#"[{"iso2":"NZ","name":"New Zealand","score":"nan","facts":{"affordability":1e200,"seasonality":-5,"visaEase":10000000000000000000}}]"#.utf8)
        let malformedCountries = try CountryAPI.decodeCountries(from: malformed, bootstrap: true)
        precondition(malformedCountries[0].score == nil && malformedCountries[0].affordabilityScore == nil)
        let top = Data(#"[{"iso2":"NZ","name":"New Zealand","scoreTotal":75,"region":123}]"#.utf8)
        let topCountries = try CountryAPI.decodeCountries(from: top)
        precondition(topCountries[0].score == 75)
        let advisory = Data(#"[{"iso2":"NZ","name":"New Zealand","advisory":{"level":2,"summary":"Source advisory description for drawer.","url":"https://example.com/advisory"}}]"#.utf8)
        let advisoryCountry = try CountryAPI.decodeCountries(from: advisory)[0]
        precondition(advisoryCountry.advisorySummary == "Source advisory description for drawer.")
        precondition(advisoryCountry.advisoryScore == 75 && advisoryCountry.advisoryUrl != nil)
        let advisoryPreview = try CountryAPI.decodeCountries(from: advisory, bootstrap: true)[0]
        precondition(advisoryPreview.advisorySummary == nil)
        print("PASS: live source advisory text survives decoding for the drawer; bootstrap does not expose it.")
        print("PASS: 250 cold-start destinations; all 12 months; currency; partial snapshot; invalid/empty/duplicate catalogs rejected; hostile numeric scores cannot trap.")
        if CommandLine.arguments.count > 2 && !CommandLine.arguments[2].hasPrefix("-") {
            let live = try CountryAPI.decodeCountries(from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2])))
            precondition(CountryAPI.isUsableCatalog(live))
            precondition(live.allSatisfy { !$0.isBootstrapPreview })
            print("PASS: actual anonymous production response decodes into a usable live catalog (\(live.count) countries).")
        }
    }
}
'''
import sys
with tempfile.TemporaryDirectory(prefix="travel-country-qa-") as tmp:
    tmp = Path(tmp)
    (tmp / "Stubs.swift").write_text(stubs)
    (tmp / "Tests.swift").write_text(test)
    # Resource copying makes Bundle.main lookup work beside the standalone executable.
    (tmp / "country_bootstrap.json").write_bytes(bundle.read_bytes())
    files = [ios / x for x in (
        "Models/Country.swift", "Models/CountryDTO.swift", "Models/ScoreWeights.swift",
        "Core/Config/APIConfig.swift", "Core/Networking/CountryAPI.swift"
    )]
    subprocess.run(["swiftc", "-module-cache-path", str(tmp / "module-cache"), "-D", "DEBUG", "-parse-as-library", *map(str, files),
                    str(tmp / "Stubs.swift"), str(tmp / "Tests.swift"), "-o", str(tmp / "Tests")], check=True)
    subprocess.run([str(tmp / "Tests"), str(bundle), *sys.argv[1:], "-TravelAFTestColdOfflineCatalog"], check=True)
print("PASS: bootstrap has complete seed coverage, no time-sensitive visa/advisory or personal score data; all 33 preview translations.")
