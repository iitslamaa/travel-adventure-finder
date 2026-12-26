#!/usr/bin/env python3
"""Guard original country scoring cards, optional prose disclosure and map scope."""
from pathlib import Path
import re

IOS = Path(__file__).resolve().parents[1] / 'apps/ios/TravelScoreriOS/Features/CountryDetail'
view = (IOS / 'Views/CountryDetailView.swift').read_text()
regular = view.split('private var regularCountryBody:', 1)[1].split('.id("countryDetailTop")', 1)[0]
for card in ('CountryAdvisoryCard', 'CountrySeasonalityCard', 'CountryVisaCard', 'CountryAffordabilityCard'):
    assert re.search(r'scrapbookSection\s*\{\s*' + card + r'\(', regular), card
assert re.search(r'scrapbookSection\s*\{\s*if shouldShowLanguageCompatibilityLoading', regular)
assert 'CountryOverviewCard(country: displayedCountry, allowsMapExpansion: true)' in regular
for name in ('CountryAdvisoryCard.swift', 'CountrySeasonalityCard.swift', 'CountryVisaCard.swift'):
    src = (IOS / name).read_text()
    assert '.background(Theme.countryDetailCardBackground(corner: 14))' in src, name
    assert 'HStack(spacing: 12)' in src and 'CountryDetailLongDescription(' in src, name
    assert 'CountryDetailCompactCard' not in src
    assert '.normalized_format' in src and '.weight_format' in src, name
advisory = (IOS / 'CountryAdvisoryCard.swift').read_text()
assert 'CountryTextHelpers.advisorySummary(level: advisoryLevel)' in advisory
assert 'fullSourceDescription: sourceDescription' in advisory
assert 'Link(String(localized: "country_detail.advisory.view_official")' in advisory
visa = (IOS / 'CountryVisaCard.swift').read_text()
assert 'country.visaAllowedDays' in visa and 'country.visaFeeUsd' in visa
assert 'Button(action: onOpenPassportSettings)' in visa
season = (IOS / 'CountrySeasonalityCard.swift').read_text()
assert 'ForEach(months, id: \\.self)' in season and 'country_detail.seasonality.footer' in season
spending = (IOS / 'CountryAffordabilityCard.swift').read_text()
assert '.background(.thinMaterial)' in spending and 'country.dailySpendActivitiesUsd' in spending
assert 'CountryDetailLongDescription' not in spending and 'CountryDetailCompactCard' not in spending
language = view.split('private struct CountryLanguageCompatibilityCard:', 1)[1].split('private struct CountryLanguageCoverageRow:', 1)[0]
assert '.prefix(6)' in language and 'CountryLanguageCoverageRow(language: language)' in language
assert 'CountryDetailCompactCard' not in language and '.sheet(' not in language
helper = (IOS / 'Views/CountryScoreSection.swift').read_text()
assert 'if overflows || hasLongSource' in helper and 'heights.full > heights.preview + 1' in helper
assert '.lineLimit(lines)' in helper and 'var lines: Int = 5' in helper
assert '.sheet(isPresented: $showsFullDescription)' in helper
assert 'Text(fullSourceDescription)' in helper and 'CountryDetailCompactCard' not in helper
assert 'var isInteractive = false' in view
assert 'mapView.selectableMapFeatures = []' in view
assert 'mapView.setCameraBoundary(' in view and 'mapView.setCameraZoomRange(' in view
assert 'CountryStaticMapView(country: country, showsBoundary: showsBoundary, isInteractive: true)' in view
assert '.matchedTransitionSource(id: country.iso2, in: mapZoomNamespace)' in view
assert '.navigationTransition(.zoom(sourceID: country.iso2, in: mapZoomNamespace))' in view
assert 'CountryMapLegacyZoomPresenter(isPresented: $showsExpandedMap' in view
assert 'marker.view.convert(marker.view.bounds, to: window)' in view
assert 'container.convert(sourceRect, from: sourceWindow)' in view
assert 'CountryMapZoomAnimator(opening: true' in view and 'CountryMapZoomAnimator(opening: false' in view
assert 'reduceMotion ? 0.18 : 0.36' in view
print('PASS: original category layouts and data; only long prose opens a drawer; selected-country map scope and source-anchored zoom.')
