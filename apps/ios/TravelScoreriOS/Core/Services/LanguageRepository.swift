//
//  LanguageRepository.swift
//  TravelScoreriOS
//
//  Created by Lama Yassine on 2/26/26.
//

import Foundation

enum AppDisplayLocale {
    static var current: Locale {
        let systemLocale = Locale.autoupdatingCurrent
        let preferredIdentifier = Bundle.main.preferredLocalizations.first ?? systemLocale.identifier
        let normalizedIdentifier = preferredIdentifier.replacingOccurrences(of: "_", with: "-")

        if normalizedIdentifier.contains("-") {
            return Locale(identifier: normalizedIdentifier)
        }

        if let regionCode = systemLocale.region?.identifier, !regionCode.isEmpty {
            return Locale(identifier: "\(normalizedIdentifier)-\(regionCode)")
        }

        return Locale(identifier: normalizedIdentifier)
    }

    static var languageCode: String {
        current.language.languageCode?.identifier.lowercased()
            ?? current.identifier.split(separator: "-").first.map { String($0).lowercased() }
            ?? "en"
    }

    static var numberFormattingLocale: Locale {
        switch languageCode {
        case "ar":
            return Locale(identifier: "ar-EG")
        case "fa", "ur":
            return Locale(identifier: "fa")
        default:
            return current
        }
    }
}

enum AppDateFormatting {
    private struct FormatKey: Hashable {
        let locale: Locale
        let calendar: Calendar.Identifier
        let timeZone: TimeZone
        let dateStyle: DateFormatter.Style
        let timeStyle: DateFormatter.Style
        let template: String?
    }

    private static var dateFormatters: [FormatKey: DateFormatter] = [:]

    private static func formatter(dateStyle: DateFormatter.Style = .none, timeStyle: DateFormatter.Style = .none, template: String? = nil) -> DateFormatter {
        let locale = AppDisplayLocale.current
        let calendar = Calendar.autoupdatingCurrent
        let timeZone = TimeZone.autoupdatingCurrent
        let key = FormatKey(locale: locale, calendar: calendar.identifier,
                            timeZone: TimeZone.current, dateStyle: dateStyle, timeStyle: timeStyle, template: template)
        if let cached = dateFormatters[key] { return cached }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = timeZone
        if let template {
            formatter.setLocalizedDateFormatFromTemplate(template)
        } else {
            formatter.dateStyle = dateStyle
            formatter.timeStyle = timeStyle
        }
        if dateFormatters.count >= 32 { dateFormatters.removeAll(keepingCapacity: true) }
        dateFormatters[key] = formatter
        return formatter
    }

    static func dateString(
        from date: Date,
        dateStyle: DateFormatter.Style = .medium,
        timeStyle: DateFormatter.Style = .none
    ) -> String {
        formatter(dateStyle: dateStyle, timeStyle: timeStyle).string(from: date)
    }

    static func dateString(from date: Date, template: String) -> String {
        formatter(template: template).string(from: date)
    }

    static func dateRangeString(start: Date, end: Date) -> String {
        let formatter = DateIntervalFormatter()
        formatter.locale = AppDisplayLocale.current
        formatter.calendar = .autoupdatingCurrent
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter.string(from: start, to: end)
    }

    static func localizedDisplayDate(from rawValue: String) -> String? {
        guard let date = parseDate(from: rawValue) else { return nil }
        return dateString(from: date, dateStyle: .medium)
    }

    private static let isoFormatters: [ISO8601DateFormatter] = [
            {
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                return formatter
            }(),
            {
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = [.withInternetDateTime]
                return formatter
            }(),
            {
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = [.withFullDate]
                return formatter
            }()
        ]

    private static func parseDate(from rawValue: String) -> Date? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        for formatter in isoFormatters {
            if let date = formatter.date(from: trimmed) {
                return date
            }
        }

        let fallbackPatterns = [
            "yyyy-MM-dd",
            "yyyy-MM-dd HH:mm:ss",
            "yyyy-MM-dd'T'HH:mm:ssZ",
            "yyyy-MM-dd'T'HH:mm:ss.SSSZ"
        ]

        for pattern in fallbackPatterns {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = .autoupdatingCurrent
            formatter.dateFormat = pattern
            if let date = formatter.date(from: trimmed) {
                return date
            }
        }

        return nil
    }
}

enum AppNumberFormatting {
    private static var cachedLocale: Locale?
    private static var cachedFormatter: NumberFormatter?
    private static var cachedDigitMap: [Character: String]?

    private static func integerFormatter() -> NumberFormatter {
        let locale = AppDisplayLocale.numberFormattingLocale
        if cachedLocale == locale, let cachedFormatter { return cachedFormatter }
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 0
        formatter.minimumFractionDigits = 0
        cachedLocale = locale
        cachedFormatter = formatter
        cachedDigitMap = nil
        return formatter
    }

    private static func localizedDigitMap() -> [Character: String] {
        let formatter = integerFormatter()
        if let cachedDigitMap { return cachedDigitMap }
        let map = Dictionary(uniqueKeysWithValues: (0...9).map { digit in
            let localized = formatter.string(from: NSNumber(value: digit)) ?? String(digit)
            return (Character(String(digit)), localized)
        })
        cachedDigitMap = map
        return map
    }

    static func integerString<T: BinaryInteger>(_ value: T) -> String {
        integerFormatter().string(from: NSNumber(value: Int64(value))) ?? String(value)
    }

    static func integerString(_ value: Double) -> String {
        integerFormatter().string(from: NSNumber(value: value)) ?? String(format: "%.0f", value)
    }

    static func localizedDigits(in text: String) -> String {
        let digitMap = localizedDigitMap()
        return String(text.flatMap { character in
            if let localizedDigit = digitMap[character] {
                return Array(localizedDigit)
            }
            return [character]
        })
    }
}

final class LanguageRepository {

    static let shared = LanguageRepository()

    private static let canonicalTravelCodeAliases: [String: String] = [
        "pes": "fa"
    ]

    private static let preferredDisplayNamesByTravelCode: [String: String] = [
        "fa": "Persian (Farsi)"
    ]

    private static let compatibilityParentByTravelCode: [String: String] = [
        "acm": "ar",
        "aeb": "ar",
        "arb": "ar",
        "ars": "ar",
        "ary": "ar",
        "arz": "ar"
    ]

    private static let searchAliasesByTravelCode: [String: [String]] = [
        "fa": ["farsi", "iran", "iranian", "iranian persian"]
    ]

    private static let localizedDisplayNameOverridesByLanguageCode: [String: [String: String]] = [
        "ar": [
            "acm": "العربية العراقية",
            "aeb": "العربية التونسية",
            "apc": "العربية الشامية",
            "arb": "العربية الفصحى",
            "ars": "العربية النجدية",
            "ary": "العربية المغربية",
            "arz": "العربية المصرية"
        ]
    ]

    private(set) var allLanguages: [AppLanguage] = []
    private var languagesByCode: [String: AppLanguage] = [:]
    private var languageByTravelCode: [String: AppLanguage] = [:]
    private var travelCodeByDisplayName: [String: String] = [:]
    private var travelCodeByAlias: [String: String] = [:]
    private var localizedAliasesBuilt = false

    private init() {
        loadLanguages()
    }

    private func loadLanguages() {
        let startedAt = Date()
        SocialFeedDebug.log("language.repository.load.start")
        guard
            let url = Bundle.main.url(forResource: "global_languages", withExtension: "json")
        else {
            SocialFeedDebug.log(
                "language.repository.load.miss duration=\(SocialFeedDebug.duration(since: startedAt))"
            )
            return
        }

        let dataStartedAt = Date()
        guard let data = try? Data(contentsOf: url) else {
            SocialFeedDebug.log(
                "language.repository.load.data_error duration=\(SocialFeedDebug.duration(since: startedAt))"
            )
            return
        }
        SocialFeedDebug.log(
            "language.repository.load.data bytes=\(data.count) " +
            "duration=\(SocialFeedDebug.duration(since: dataStartedAt))"
        )

        let decodeStartedAt = Date()
        guard let decoded = try? JSONDecoder().decode([AppLanguage].self, from: data) else {
            SocialFeedDebug.log(
                "language.repository.load.decode_error duration=\(SocialFeedDebug.duration(since: decodeStartedAt)) " +
                "total_duration=\(SocialFeedDebug.duration(since: startedAt))"
            )
            return
        }
        SocialFeedDebug.log(
            "language.repository.load.decode languages=\(decoded.count) " +
            "duration=\(SocialFeedDebug.duration(since: decodeStartedAt))"
        )

        let sortStartedAt = Date()
        self.allLanguages = decoded.sorted { $0.displayName < $1.displayName }
        SocialFeedDebug.log(
            "language.repository.load.sort languages=\(allLanguages.count) " +
            "duration=\(SocialFeedDebug.duration(since: sortStartedAt))"
        )
        rebuildLookups()
        SocialFeedDebug.log(
            "language.repository.load.end languages=\(allLanguages.count) " +
            "duration=\(SocialFeedDebug.duration(since: startedAt))"
        )
    }

    func canonicalLanguageCode(for rawValue: String) -> String? {
        guard let travelCode = resolveLanguage(for: rawValue, includeLocalizedAliases: false)?.travelLanguageCode else {
            return nil
        }

        return Self.canonicalTravelCodeAliases[travelCode] ?? travelCode
    }

    func displayName(for rawValue: String) -> String {
        if let language = resolveLanguage(for: rawValue) {
            return preferredDisplayName(for: language)
        }

        let normalized = normalizeLookupKey(rawValue)
        guard !normalized.isEmpty else { return rawValue }
        return rawValue
            .replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .localizedCapitalized
    }

    func localizedDisplayName(for rawValue: String, locale: Locale = AppDisplayLocale.current) -> String {
        if let language = resolveLanguage(for: rawValue) {
            let canonicalCode = canonicalLanguageCode(for: language.travelLanguageCode)
                ?? language.travelLanguageCode

            let localeLanguageCode = locale.language.languageCode?.identifier.lowercased()
                ?? locale.identifier.split(separator: "-").first.map { String($0).lowercased() }
                ?? AppDisplayLocale.languageCode

            if let override = Self.localizedDisplayNameOverridesByLanguageCode[localeLanguageCode]?[canonicalCode] {
                return override
            }

            if let localized = locale.localizedString(forLanguageCode: canonicalCode), !localized.isEmpty {
                return localized.localizedCapitalized
            }

            if let localized = locale.localizedString(forLanguageCode: language.code), !localized.isEmpty {
                return localized.localizedCapitalized
            }

            return preferredDisplayName(for: language)
        }

        let normalized = normalizeLookupKey(rawValue)
        guard !normalized.isEmpty else { return rawValue }

        if let localized = locale.localizedString(forLanguageCode: normalized), !localized.isEmpty {
            return localized.localizedCapitalized
        }

        return rawValue
    }

    func preferredDisplayName(for language: AppLanguage) -> String {
        let travelCode = canonicalLanguageCode(for: language.travelLanguageCode)
            ?? language.travelLanguageCode

        return Self.preferredDisplayNamesByTravelCode[travelCode] ?? language.displayName
    }

    func compatibilityLanguageCodes(for rawValue: String) -> Set<String> {
        let normalized = normalizeLookupKey(rawValue)
        guard !normalized.isEmpty else { return [] }

        var codes = Set([normalized])

        if let language = resolveLanguage(for: rawValue) {
            let languageCode = normalizeLookupKey(language.code)
            let travelCode = normalizeLookupKey(language.travelLanguageCode)
            let canonicalTravelCode = normalizeLookupKey(canonicalLanguageCode(for: language.travelLanguageCode) ?? language.travelLanguageCode)

            codes.formUnion([languageCode, travelCode, canonicalTravelCode])

            if let parent = Self.compatibilityParentByTravelCode[canonicalTravelCode] {
                codes.insert(parent)
            }
            if let parent = Self.compatibilityParentByTravelCode[travelCode] {
                codes.insert(parent)
            }
        }

        if let parent = Self.compatibilityParentByTravelCode[normalized] {
            codes.insert(parent)
        }

        return codes
    }

    func resolveLanguage(for rawValue: String) -> AppLanguage? {
        resolveLanguage(for: rawValue, includeLocalizedAliases: true)
    }

    private func resolveLanguage(for rawValue: String, includeLocalizedAliases: Bool) -> AppLanguage? {
        let normalized = normalizeLookupKey(rawValue)
        guard !normalized.isEmpty else { return nil }

        if let direct = languagesByCode[normalized] {
            return direct
        }

        if let travelMatch = languageByTravelCode[normalized] {
            return travelMatch
        }

        if let travelCode = travelCodeByDisplayName[normalized] {
            return languageByTravelCode[travelCode]
        }

        if let travelCode = travelCodeByAlias[normalized] {
            return languageByTravelCode[travelCode]
        }

        guard includeLocalizedAliases else {
            return nil
        }

        buildLocalizedAliasesIfNeeded()

        if let travelCode = travelCodeByAlias[normalized] {
            return languageByTravelCode[travelCode]
        }

        return nil
    }

    func matchesSearchQuery(_ query: String, language: AppLanguage) -> Bool {
        let normalizedQuery = normalizeLookupKey(query)
        guard !normalizedQuery.isEmpty else { return true }

        let travelCode = canonicalLanguageCode(for: language.travelLanguageCode)
            ?? language.travelLanguageCode

        let searchableTerms = Set([
            normalizeLookupKey(language.displayName),
            normalizeLookupKey(language.code),
            normalizeLookupKey(language.travelLanguageCode)
        ] + (Self.searchAliasesByTravelCode[travelCode] ?? []).map(normalizeLookupKey))

        return searchableTerms.contains { $0.contains(normalizedQuery) }
    }

    private func rebuildLookups() {
        languagesByCode = Dictionary(
            uniqueKeysWithValues: allLanguages.map {
                (normalizeLookupKey($0.code), $0)
            }
        )

        languageByTravelCode = [:]
        for language in allLanguages {
            languageByTravelCode[language.travelLanguageCode] = languageByTravelCode[language.travelLanguageCode] ?? language
        }

        travelCodeByDisplayName = [:]
        for language in allLanguages {
            let normalizedDisplayName = normalizeLookupKey(language.displayName)
            guard !normalizedDisplayName.isEmpty else { continue }
            travelCodeByDisplayName[normalizedDisplayName] = travelCodeByDisplayName[normalizedDisplayName] ?? language.travelLanguageCode
        }

        travelCodeByAlias = [:]
        for (travelCode, aliases) in Self.searchAliasesByTravelCode {
            for alias in aliases {
                travelCodeByAlias[normalizeLookupKey(alias)] = travelCode
            }
        }

        for language in allLanguages {
            let canonicalCode = canonicalLanguageCode(for: language.travelLanguageCode)
                ?? language.travelLanguageCode

            let aliasCandidates = [
                language.displayName,
                preferredDisplayName(for: language),
                language.code,
                language.travelLanguageCode,
                canonicalCode
            ]

            for alias in aliasCandidates {
                let normalizedAlias = normalizeLookupKey(alias)
                if !normalizedAlias.isEmpty {
                    travelCodeByAlias[normalizedAlias] = canonicalCode
                }
            }
        }

        localizedAliasesBuilt = false
    }

    private func buildLocalizedAliasesIfNeeded() {
        guard !localizedAliasesBuilt else { return }
        localizedAliasesBuilt = true

        let startedAt = Date()
        SocialFeedDebug.log("language.repository.localized_aliases.start languages=\(allLanguages.count)")

        let supportedLocaleIdentifiers = Set(
            Bundle.main.localizations
                .filter { $0 != "Base" }
                + [AppDisplayLocale.current.identifier]
        )

        for language in allLanguages {
            let canonicalCode = canonicalLanguageCode(for: language.travelLanguageCode)
                ?? language.travelLanguageCode

            for localeIdentifier in supportedLocaleIdentifiers {
                let locale = Locale(identifier: localeIdentifier)
                let localizedCandidates = [
                    locale.localizedString(forLanguageCode: canonicalCode),
                    locale.localizedString(forLanguageCode: language.code),
                    locale.localizedString(forIdentifier: canonicalCode),
                    locale.localizedString(forIdentifier: language.code)
                ]

                for localized in localizedCandidates.compactMap({ $0 }) {
                    let normalizedAlias = normalizeLookupKey(localized)
                    if !normalizedAlias.isEmpty {
                        travelCodeByAlias[normalizedAlias] = canonicalCode
                    }
                }
            }
        }

        SocialFeedDebug.log(
            "language.repository.localized_aliases.end languages=\(allLanguages.count) " +
            "locales=\(supportedLocaleIdentifiers.count) aliases=\(travelCodeByAlias.count) " +
            "duration=\(SocialFeedDebug.duration(since: startedAt))"
        )
    }

    private func normalizeLookupKey(_ rawValue: String) -> String {
        rawValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
            .folding(options: [.diacriticInsensitive, .widthInsensitive, .caseInsensitive], locale: .current)
            .lowercased()
    }
}
