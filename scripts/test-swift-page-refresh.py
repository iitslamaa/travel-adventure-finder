#!/usr/bin/env python3
"""Run the production page refresh coordinator and expense three-way merge."""
from pathlib import Path
import subprocess
import tempfile
import json

root = Path(__file__).resolve().parents[1]
ios = root / "apps/ios/TravelScoreriOS"
page = (ios / "DesignSystem/PageRefresh.swift").read_text()
planner = (ios / "Features/Planning/PlanningView.swift").read_text()
coordinator = page[page.index("@MainActor\nfinal class PageRefreshCoordinator"):page.index("private struct PageRefreshModifier")]
merge = planner[planner.index("enum TripPlannerRefreshMerge"):planner.index("private struct TripPlannerReportingCurrencyControl")]
test = r'''
struct Expense: Identifiable, Equatable {
    let id: Int
    let amount: Int
}

@MainActor
final class Counter {
    var calls = 0
    func load() async {
        calls += 1
        try? await Task.sleep(for: .milliseconds(75))
    }
}

@main struct Tests {
    @MainActor static func main() async {
        let coordinator = PageRefreshCoordinator()
        let counter = Counter()
        // Opening a page and immediately pulling must wait for one real request.
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask { await coordinator.run(scope: "trip-a") { await counter.load() } }
            }
        }
        precondition(counter.calls == 1 && !coordinator.isRefreshing)
        // A second visit must fetch again (not be permanently marked as loaded).
        await coordinator.run(scope: "trip-a") { await counter.load() }
        precondition(counter.calls == 2)
        // A different account/scope must never join the old request.
        let first = Task { await coordinator.run(scope: "user-a") { await counter.load() } }
        while counter.calls < 3 { await Task.yield() }
        await coordinator.run(scope: "user-b") { await counter.load() }
        await first.value
        precondition(counter.calls == 4 && !coordinator.isRefreshing)
        print("PASS: overlapping refreshes coalesce; revisit revalidates; scope changes isolate work; state clears.")

        let baseline = [Expense(id: 1, amount: 10), Expense(id: 2, amount: 20), Expense(id: 3, amount: 30)]
        let latest = [Expense(id: 1, amount: 15), Expense(id: 2, amount: 25), Expense(id: 3, amount: 30), Expense(id: 4, amount: 40)]
        let edit = [Expense(id: 1, amount: 10), Expense(id: 2, amount: 22), Expense(id: 5, amount: 50)]
        let result = TripPlannerRefreshMerge.expenses(baseline: baseline, edited: edit, latest: latest)
        precondition(result == [Expense(id: 1, amount: 15), Expense(id: 2, amount: 22), Expense(id: 4, amount: 40), Expense(id: 5, amount: 50)])
        precondition(TripPlannerRefreshMerge.expenses(baseline: baseline, edited: baseline, latest: latest) == latest)
        print("PASS: unchanged expenses preserve remote values; local edits and deletions apply; other members' additions survive.")
    }
}
'''
with tempfile.TemporaryDirectory(prefix="trip-refresh-test-") as folder:
    source = Path(folder) / "Tests.swift"
    source.write_text("import Foundation\nimport Combine\n" + coordinator + merge + test)
    binary = Path(folder) / "tests"
    subprocess.run(["swiftc", "-swift-version", "5", "-module-cache-path", str(Path(folder) / "module-cache"), "-parse-as-library", str(source), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)

catalog = json.loads((ios / "App/Resources/Localizable.xcstrings").read_text())
locales = {key for value in catalog["strings"].values() for key in value.get("localizations", {})}
assert set(catalog["strings"]["common.refresh"]["localizations"]) == locales
print(f"PASS: accessible refresh label localized in all {len(locales)} app languages.")

# Navigation destinations can be hosted outside the parent view's environment.
# Make the same TripPlannerStore mandatory at every live-trip destination.
for name in ("TripPlannerDetailView", "TripPlannerChecklistEditorView",
             "TripPlannerExpensesEditorView", "TripPlannerTripScoreBreakdownView"):
    declaration = f"private struct {name}: View {{\n    @ObservedObject var tripStore: TripPlannerStore"
    assert declaration in planner, name
    constructors = planner.split(f"{name}(\n")[1:]
    assert len(constructors) == (2 if name == "TripPlannerChecklistEditorView" else 1), name
    for constructor in constructors:
        assert constructor.splitlines()[0].strip().startswith(
            "tripStore: store," if name == "TripPlannerDetailView" else "tripStore: tripStore,"
        ), name
print("PASS: all live-trip navigation destinations receive the same required TripPlannerStore explicitly.")

# A C-string %s expects a pointer, whereas the checklist passes a Swift String.
visa_formats = catalog["strings"]["trip_planner.checklist.visa_items_format"]["localizations"]
assert all("%s" not in locale["stringUnit"]["value"] for locale in visa_formats.values())
print("PASS: checklist visa count formats do not interpret Swift strings as C pointers.")

assert "let onOpen: @MainActor (UUID) async -> Bool" in planner
print("PASS: notification sheet async callback is explicitly actor-isolated for older SwiftUI runtimes.")
