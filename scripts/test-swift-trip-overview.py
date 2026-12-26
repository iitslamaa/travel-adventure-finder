#!/usr/bin/env python3
"""Guard the compact trip overview's navigation and state-preserving edit paths."""
from pathlib import Path
import json

root = Path(__file__).resolve().parents[1]
planner = (root / "apps/ios/TravelScoreriOS/Features/Planning/PlanningView.swift").read_text()

def section(start: str, end: str) -> str:
    return planner.split(start, 1)[1].split(end, 1)[0]

detail = section("private struct TripPlannerDetailView: View {", "private struct TripPlannerOverviewDivider:")
assert "tripOverviewSection\n                        planningToolsSection" in detail
assert "tripActions" not in detail
assert "private var tripDetailsSection" not in detail
assert "private var travelersSection" not in detail
assert "private var countriesSection" not in detail
assert "Theme.titleBanner(trip.title)" in detail
for name in ("dates", "editBasics", "editTravelers", "editCountries", "travelers", "countries", "itinerary", "checklist", "expenses", "stats"):
    assert f'tripPlanner.overview.{name}"' in detail, name
assert detail.count("TripPlannerDatesDetailPage(") == 2
assert "TripPlannerCountriesEditorView(trip: trip, onSave: saveTripChanges)" in detail
assert detail.count("TripPlannerFriendsEditorView(") == 2
assert "initiallyEditing: true" in detail
assert "CountryDetailView(country: country)" in detail
assert "TripPlannerInlineAvailabilityEditor(" not in detail
assert "TripPlannerDatesDetailPage(" in detail
assert "TripPlannerAvailabilityDetailPage(" not in detail
assert "openChecklistEditor(mode: .itinerary)" in detail
assert "openChecklistEditor(mode: .preparation)" in detail
rows = detail.split("private var planningToolsSection:", 1)[1].split("var body:", 1)[0]
assert rows.index("itinerarySection") < rows.index("checklistSection") < rows.index("expensesSectionLink") < rows.index("statsSectionLink")
assert "visibleLimit: 4" in detail
assert ".lineLimit(2)" in detail
assert "onAddToCalendar(trip)" not in detail and "showingDeleteOptions = true" not in detail
assert "onDelete: onDelete, onSave: saveTripChanges" in detail
dates = section("private struct TripPlannerDatesDetailPage: View {", "private struct TripPlannerBasicsEditorView: View {")
assert "if isGroupTrip" in dates and "TripPlannerInlineAvailabilityEditor(trip: trip, onSave: onSave)" in dates
assert "onAddToCalendar(trip)" in dates and "trip.startDate != nil, trip.endDate != nil" in dates
assert "return trip.friends.map { resolvedByID[$0.id] ?? $0 }" in detail
assert "return trip.countryIds.map { id in" in detail
assert ".pageRefresh(scope: trip.id.uuidString)" in detail
assert ".onReceive(tripStore.$trips)" in detail

assert "@ObservedObject var tripStore: TripPlannerStore" in dates
assert "tripStore.trips.first(where: { $0.id == initialTrip.id })" in dates
assert "await tripStore.refresh()" in dates
assert 'DatePicker("trip_planner.start"' in dates and 'DatePicker("trip_planner.end"' in dates
assert "Toggle(" not in dates and "TripPlannerBasicsEditorView(" not in dates
assert "availability: latest.availability" in dates
assert "wouldDiscardPlans" in dates and "item.hasLinkedExpenseDetails" in dates
assert "dayPlans: TripPlannerDayPlanBuilder.syncedDayPlans(" in dates
assert "expenses: latest.expenses" in dates
assert "packingProgressEntries: latest.packingProgressEntries" in dates

basics = section("private struct TripPlannerBasicsEditorView: View {", "private struct TripPlannerFriendsEditorView:")
assert "datesOnly" not in basics and "DatePicker(" not in basics
assert "showingDeleteOptions = true" in basics and "pendingDeleteChoice" in basics
assert "availability: trip.availability" in basics
assert "dayPlans: trip.dayPlans" in basics
assert "expenses: trip.expenses" in basics
assert "packingProgressEntries: trip.packingProgressEntries" in basics
assert "TripPlannerDetectedLinkList(text: notes)" in basics

travelers = section("private struct TripPlannerFriendsEditorView: View {", "private struct TripPlannerInlineAvailabilityEditor:")
assert "if isEditing" in travelers and "beginEditing()" in travelers and "stopEditing()" in travelers
assert "TripPlannerProfileDestinationView(userId: friend.id)" in travelers
assert ".fill(Theme.controlPaper)" in travelers
assert "usernameSearch.results" in travelers and "availableFriends" in travelers
assert "selectedFriendIds.remove(friend.id)" in travelers
assert "selectedFriendIds.subtracting(originalFriendIds).subtracting(protectedIDs)" in travelers
assert "originalFriendIds.subtracting(selectedFriendIds).subtracting(protectedIDs)" in travelers
assert "latest.friendIds.filter { !removed.contains($0) }" in travelers
assert "expenses: latest.expenses" in travelers and "dayPlans: latest.dayPlans" in travelers
assert "trip.friends" in travelers and "knownSnapshots" in travelers
assert "TripPlannerPackingListView" in planner
packing = section("private struct TripPlannerPackingListView: View {", "private struct TripPlannerPersonalPackingEntryRow:")
assert "trip_planner.packing.list_subtitle" not in packing
assert "trip_planner.packing.liquids_hint" in packing
assert "if !sharedEntries.isEmpty" in packing
assert "trip_planner.packing.progress_empty" not in packing
assert "trip_planner.add_tentative_dates" not in planner

expense = section("private struct TripPlannerExpensesPreviewSection: View {", "private struct TripPlannerExpensesSection:")
assert "expense" in expense and "expenses.reduce(0)" in expense
assert "expenses.allSatisfy(\\.isSettled)" in expense
assert "requestedCurrencyCode: currencyCode" in expense
assert "snapshot: currencyPreferenceStore.tripExchangeRateSnapshot" in expense
assert "amountValue(totalSpent, size: 17)" in expense
workspace = section("private struct TripPlannerChecklistEditorView: View {", "private struct TripPlannerExpensesPreviewSection: View {")
assert "if mode == .preparation" in workspace
assert "preparationSection\n                            pendingReservationsSection\n                            preparationTasksSection" in workspace
assert "itineraryDateStrip" in workspace and "TripPlannerChecklistMonthCard(" in workspace
assert "showingMonthCalendar.toggle()" in workspace and "initialDay: reservation.day.date, initialItemID: reservation.item.id" in workspace
assert "itineraryItemSummary(item)" in workspace and "if expandedDayItemID == item.id" in workspace
assert "expandedDayItemID = newItem.id" in workspace
assert workspace.count("let initialOverallItems = TripPlannerChecklistBuilder.syncedOverallChecklistItems(") == 1
assert "TripPlannerVisaChecklistView(" in workspace and "TripPlannerPackingListView(" in workspace
assert "TripPlannerAppsToDownloadView(" in workspace
# Every scrapbook-titled nested planner page must hide the redundant native
# navigation bar and use the same safe-area-aligned back control.
import re
for name in (
    "TripPlannerView", "TripPlannerComposerView", "TripPlannerDetailView",
    "TripPlannerOverviewCollectionPage", "TripPlannerBasicsEditorView",
    "TripPlannerAvailabilityEditorView", "TripPlannerCountriesEditorView",
    "TripPlannerItineraryEditorView", "TripPlannerAppsToDownloadView",
    "TripPlannerChecklistEditorView", "TripPlannerVisaChecklistView",
    "TripPlannerPackingListView", "TripPlannerExpensesEditorView",
    "TripPlannerTripScoreBreakdownView",
):
    nested = re.split(r"(?m)^private struct |^struct ", planner.split("struct " + name, 1)[1], maxsplit=1)[0]
    assert "Theme.titleBanner(" in nested, name
    assert ".tripPlannerNavigationChrome" in nested, name
apps = section("private struct TripPlannerAppsToDownloadView: View {", "private struct TripPlannerRideAppCountryCard:")
assert "trip_planner.apps_to_download.intro" not in apps
assert "TripPlannerRideAppCountryCard(guide: guide)" in apps

assert "dayPlans: hasDayPlanEdits ? snapshot.dayPlans : trip.dayPlans" in workspace
assert "snapshot.dayPlans != lastSavedSnapshot.dayPlans" in workspace
assert "TripPlannerAccommodationNights.applying(accommodationNightEdits, to: trip.expenses" in workspace
assert "expenses: updatedExpenses" in workspace
assert "itineraryAccommodationSection(plan: plan," in workspace
assert "accommodationBookingRows(assigned, for: plan.date)" in workspace
assert "itineraryItemSummary(item, bookingTitles: titles)" in workspace
assert "if let itemIndex, !hidesPlaceholder" in workspace
assert "TripPlannerAccommodationNights.isEmptyPlaceholder(" in workspace
assert "accommodationLinkActions(for: plan.date)" in workspace
assert "unlinkAccommodation(booking, from: date)" in workspace
assert "undoAccommodationUnlink(undo)" in workspace
assert "stageAccommodationNights(expenseID:" in workspace
accommodation = workspace.split("private func itineraryAccommodationSection(", 1)[1].split("private func itineraryItemSummary(", 1)[0]
assert accommodation.index("if expanded") < accommodation.index("accommodationBookingRows") < accommodation.index("accommodationLinkActions") < accommodation.index("itineraryItemEditor")
assert "if assigned.isEmpty" in accommodation
assert "updatedExpenseSync(" not in accommodation
assert "linkedExpenseAmount:" not in accommodation
assert "onEdit: expense.category == .accommodation" in workspace
assert "onAssignNights" not in planner
assert '"Assign nights"' not in planner
assert "TripPlannerAccommodationNightPicker(" in workspace
assert "onApply(booking.id, Set(booking.accommodationNightKeys ?? []).union([night]))" in planner
assert "onApply(selectedExpense.id, selectedKeys)" in planner
assert "if category == .accommodation {\n                            TripPlannerStayDateFields" in planner
stay_catalog = json.loads((root / "apps/ios/TravelScoreriOS/App/Resources/TripAccommodationLinks.xcstrings").read_text())["strings"]
for key in ("Link booking", "Choose booking", "Stay dates", "Add stay dates", "Check-in", "Check-out", "Stay nights", "Booking total", "Unlink booking", "Undo unlink"):
    assert len(stay_catalog[key]["localizations"]) == 33

assert "overallChecklistItems: mode == .preparation ? snapshot.overallItems : trip.overallChecklistItems" in workspace
assert "packingProgressEntries: mode == .preparation ? snapshot.packingProgressEntries : trip.packingProgressEntries" in workspace
pending = section("private struct TripPlannerPendingReservation: Identifiable {", "private struct TripPlannerChecklistPreviewSection: View {")
assert "!item.isCompleted" in pending and "seen.insert(item.expenseSyncKey).inserted" in pending
assert "!placeholder" in pending
catalog = json.loads((root / "apps/ios/TravelScoreriOS/App/Resources/Localizable.xcstrings").read_text())["strings"]
for key in ("preparation", "insights", "reservations", "todos", "calendar", "add_to_itinerary"):
    assert len(catalog[f"trip_planner.workspace.{key}"]["localizations"]) == 33, key
for key in ("trip_planner.travelers.remove", "trip_planner.dates.preserve_itinerary"):
    assert len(catalog[key]["localizations"]) == 33, key
print("PASS: compact overview preserves all metadata editors, profile/country routes, live availability, original expense ledger and refresh, and date-only edits preserve unrelated state.")
