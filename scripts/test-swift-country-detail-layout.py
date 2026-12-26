#!/usr/bin/env python3
"""Guard the existing scrapbook surfaces and selected-country map scope."""
from pathlib import Path
import re

IOS = Path(__file__).resolve().parents[1] / "apps/ios/TravelScoreriOS/Features/CountryDetail"
view = (IOS / "Views/CountryDetailView.swift").read_text()
regular = view.split("private var regularCountryBody:", 1)[1].split('.id("countryDetailTop")', 1)[0]
for card in ("CountryAdvisoryCard", "CountrySeasonalityCard", "CountryVisaCard", "CountryAffordabilityCard"):
    assert re.search(r"scrapbookSection\s*\{\s*" + card + r"\(", regular), card
assert re.search(r"scrapbookSection\s*\{\s*if shouldShowLanguageCompatibilityLoading", regular)
assert "CountryOverviewCard(country: displayedCountry, allowsMapExpansion: true)" in regular
for name in ("CountryAdvisoryCard.swift", "CountrySeasonalityCard.swift", "CountryVisaCard.swift"):
    assert ".countryDetailSummarySurface()" in (IOS / name).read_text(), name
helper = (IOS / "Views/CountryScoreSection.swift").read_text()
surface = helper.split("func countryDetailSummarySurface()", 1)[1].split("// Compare", 1)[0]
assert ".background(Theme.countryDetailCardBackground(corner: 14))" in surface
assert ".clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))" in surface
assert ".background(.thinMaterial)" in (IOS / "CountryAffordabilityCard.swift").read_text()
assert "var isInteractive = false" in view
assert "mapView.selectableMapFeatures = []" in view
assert "mapView.setCameraBoundary(" in view and "mapView.setCameraZoomRange(" in view
assert "CountryStaticMapView(country: country, showsBoundary: showsBoundary, isInteractive: true)" in view
print("PASS: original outer scrapbook layers, inner materials and radius; map stays scoped to the selected country.")
