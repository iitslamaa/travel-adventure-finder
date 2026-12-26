#!/usr/bin/env python3
"""Verify measured floating-dock clearance and navigation-screen adoption."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
IOS = ROOT / "apps/ios/TravelScoreriOS"
root_source = (IOS / "App/RootTabView.swift").read_text()
start = root_source.index("enum FloatingDockLayout {")
end = root_source.index("\nprivate struct FloatingDockViewportModifier", start)
source = root_source[start:end]
with tempfile.TemporaryDirectory() as tmp:
    path = Path(tmp)
    test = path / "main.swift"
    test.write_text("import Foundation\n" + source + """
precondition(FloatingDockLayout.clearance(viewportBottom: 840, dockTop: 780) == 68)
precondition(FloatingDockLayout.clearance(viewportBottom: 788, dockTop: 780) == 16)
precondition(FloatingDockLayout.clearance(viewportBottom: 780, dockTop: 780) == 8)
precondition(FloatingDockLayout.clearance(viewportBottom: 760, dockTop: 780) == 0)
precondition(FloatingDockLayout.clearance(viewportBottom: 430, dockTop: 780) == 0)
precondition(FloatingDockLayout.clearance(viewportBottom: 840, dockTop: nil) == 0)
precondition(FloatingDockLayout.clearance(viewportBottom: 840, dockTop: .infinity) == 0)
print("PASS: dock overlap, pre-reserved safe area, keyboard, modal and invalid geometry")
""")
    executable = path / "dock-test"
    subprocess.run(["swiftc", "-module-cache-path", str(path / "modules"), str(test), "-o", str(executable)], check=True)
    subprocess.run([str(executable)], check=True)

# All docked main navigation screens use one viewport. Modal editors keep
# native safe-area layout; a shared country picker disables the dock explicitly.
paths = [
    "Features/Friends/Views/FriendsView.swift",
    "Features/Friends/Views/FriendRequestsView.swift",
    "Features/Discovery/Views/DiscoveryView.swift",
    "Features/Discovery/Views/CountryListView.swift",
    "Features/Discovery/Components/DiscoveryMap/DiscoveryMapView.swift",
    "Features/Discovery/Components/ScoreWorldMap/ScoreWorldMapView.swift",
    "Features/Seasonality/Views/WhenToGoView.swift",
    "Features/CountryDetail/Views/CountryDetailView.swift",
    "Features/MyTravels/Views/MyTravelsView.swift",
    "Features/MyTravels/Views/BucketListView.swift",
    "Features/Social/Views/SocialView.swift",
    "Features/Profile/Views/ProfileView.swift",
    "Features/Feedback/FeedbackView.swift",
    "Features/Legal/Views/LegalView.swift",
    "App/RootTabView.swift",
]
for path in paths:
    body = (IOS / path).read_text()
    assert ".floatingDockViewport(" in body, path
    assert "floatingTabBarInset +" not in body, path
planner = (IOS / "Features/Planning/PlanningView.swift").read_text()
for name in ["ListsView", "TripPlannerView", "TripPlannerComposerView", "TripPlannerDetailView",
             "TripPlannerBasicsEditorView", "TripPlannerAvailabilityEditorView",
             "TripPlannerCountriesEditorView", "TripPlannerItineraryEditorView", "TripPlannerAppsToDownloadView",
             "TripPlannerChecklistEditorView", "TripPlannerVisaChecklistView", "TripPlannerPackingListView",
             "TripPlannerExpensesEditorView", "TripPlannerTripScoreBreakdownView"]:
    start = planner.index("struct " + name + ": View")
    end = planner.find("\nprivate struct ", start + 1)
    body = planner[start:end if end != -1 else None]
    assert ".floatingDockViewport()" in body, name
# The inline traveler/date editors share a single dock-aware collection container.
collection = planner.split("private struct TripPlannerOverviewCollectionPage<", 1)[1].split("private struct TripPlannerDatesDetailPage:", 1)[0]
assert ".floatingDockViewport()" in collection
for name in ("TripPlannerFriendsEditorView", "TripPlannerDatesDetailPage"):
    editor = planner.split("private struct " + name + ": View", 1)[1].split("\nprivate struct ", 1)[0]
    assert "TripPlannerOverviewCollectionPage(" in editor, name
assert ".environment(\\.floatingDockTop, nil)" in planner
requests = (IOS / paths[1]).read_text()
assert "searchResultsMaxHeight" not in requests
assert requests.count("ScrollView {") == 1
print("PASS: docked navigation routes use measured clearance; Requests uses one vertical scroll and picker opts out")
