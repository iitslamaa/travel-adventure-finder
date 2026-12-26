#!/usr/bin/env python3
"""Guard the compact trip overview's navigation and state-preserving edit paths."""
from pathlib import Path

root = Path(__file__).resolve().parents[1]
planner = (root / "apps/ios/TravelScoreriOS/Features/Planning/PlanningView.swift").read_text()

def section(start: str, end: str) -> str:
    return planner.split(start, 1)[1].split(end, 1)[0]

detail = section("private struct TripPlannerDetailView: View {", "private struct TripPlannerOverviewDivider:")
assert "tripOverviewSection\n                        planningToolsSection\n                        tripActions" in detail
assert "private var tripDetailsSection" not in detail
assert "private var travelersSection" not in detail
assert "private var countriesSection" not in detail
assert "Theme.titleBanner(trip.title)" in detail
for name in ("dates", "editBasics", "editTravelers", "editCountries", "travelers", "countries", "checklist", "expenses", "stats", "availability"):
    assert f'tripPlanner.overview.{name}"' in detail, name
assert "TripPlannerBasicsEditorView(trip: trip, datesOnly: true, onSave: saveTripChanges)" in detail
assert "TripPlannerCountriesEditorView(trip: trip, onSave: saveTripChanges)" in detail
assert "TripPlannerFriendsEditorView(trip: trip, onSave: saveTripChanges)" in detail
assert "TripPlannerProfileDestinationView(userId: friend.id)" in detail
assert "CountryDetailView(country: country)" in detail
assert "TripPlannerInlineAvailabilityEditor(" not in detail
assert "TripPlannerAvailabilityDetailPage(" in detail
assert "visibleLimit: 4" in detail
assert ".lineLimit(2)" in detail
assert "onAddToCalendar(trip)" in detail and "showingDeleteOptions = true" in detail
assert "return trip.friends.map { resolvedByID[$0.id] ?? $0 }" in detail
assert "return trip.countryIds.map { id in" in detail
assert ".pageRefresh(scope: trip.id.uuidString)" in detail
assert ".onReceive(tripStore.$trips)" in detail

availability = section("private struct TripPlannerAvailabilityDetailPage: View {", "private struct TripPlannerBasicsEditorView:")
assert "@ObservedObject var tripStore: TripPlannerStore" in availability
assert "tripStore.trips.first(where: { $0.id == initialTrip.id })" in availability
assert "TripPlannerInlineAvailabilityEditor(trip: trip, onSave: onSave)" in availability
assert "await tripStore.refresh()" in availability

basics = section("private struct TripPlannerBasicsEditorView: View {", "private struct TripPlannerFriendsEditorView:")
assert "if !datesOnly" in basics
assert "notes: datesOnly ? trip.notes" in basics
assert "availability: datesChanged ? updatedAvailability() : trip.availability" in basics
assert "dayPlans: datesChanged ? TripPlannerDayPlanBuilder.syncedDayPlans(" in basics
assert ") : trip.dayPlans" in basics
assert "expenses: trip.expenses" in basics
assert "packingProgressEntries: trip.packingProgressEntries" in basics
assert "TripPlannerDetectedLinkList(text: notes)" in basics

expense = section("private struct TripPlannerExpensesPreviewSection: View {", "private struct TripPlannerExpensesSection:")
assert "expense" in expense and "expenses.reduce(0)" in expense
assert "expenses.allSatisfy(\\.isSettled)" in expense
assert "requestedCurrencyCode: currencyCode" in expense
assert "snapshot: currencyPreferenceStore.tripExchangeRateSnapshot" in expense
assert "amountValue(totalSpent, size: 17)" in expense
print("PASS: compact overview preserves all metadata editors, profile/country routes, live availability, original expense ledger and refresh, and date-only edits preserve unrelated state.")
