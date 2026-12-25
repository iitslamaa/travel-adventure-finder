#!/usr/bin/env python3
"""Run the real shared membership coordinator against isolated in-memory doubles.

No Supabase, user preferences, simulator files, or account data are touched.
The visual controls are exercised separately in Xcode/simulator QA.
"""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "apps/ios/TravelScoreriOS/Features/Profile/ViewModels/ProfileViewModel+Countries.swift"
source = SOURCE.read_text()
start = source.index("    func setCountryMembership(")
end = source.index("    // MARK: - Bucket Toggle", start)
method = source[start:end]
# Compile the actual archive policy with a minimal country model double.
country_source = (ROOT / "apps/ios/TravelScoreriOS/Models/Country.swift").read_text()
policy = country_source[country_source.index("enum RestrictedTerritoryCatalog {"):country_source.index("struct Country: Identifiable, Hashable {")]


harness = r'''
import Foundation
struct Country { let id: String }
''' + policy + r'''

enum PlanningListKind { case bucket, visited }
@MainActor
final class SessionManager {
    var userId: UUID?
    var isAuthenticated: Bool { userId != nil }
    init(_ userId: UUID?) { self.userId = userId }
}
@MainActor
final class BucketListStore {
    var ids: Set<String>
    init(_ ids: Set<String>) { self.ids = ids }
    func replace(with ids: Set<String>) { self.ids = ids }
}
@MainActor
final class TraveledStore {
    var ids: Set<String>
    init(_ ids: Set<String>) { self.ids = ids }
    func replace(with ids: Set<String>) { self.ids = ids }
}
@MainActor
final class ProfileViewModel {
    let userId: UUID
    var isSavingCountryMembership = false
    var viewedBucketListCountries: Set<String> = []
    var viewedTraveledCountries: Set<String> = []
    var calls = 0
    var fail = false
    var afterWrite: (() -> Void)?
    init(_ id: UUID) { userId = id }
    func computeOrderedLists() {}
    func toggleBucket(_ id: String, recordActivity: Bool) async -> Bool {
        calls += 1
        if fail { return false }
        if viewedBucketListCountries.contains(id) { viewedBucketListCountries.remove(id) } else { viewedBucketListCountries.insert(id) }
        afterWrite?()
        return true
    }
    func toggleTraveled(_ id: String, recordActivity: Bool) async -> Bool {
        calls += 1
        if fail { return false }
        if viewedTraveledCountries.contains(id) { viewedTraveledCountries.remove(id) } else { viewedTraveledCountries.insert(id) }
        afterWrite?()
        return true
    }
''' + method + r'''
}
@main
struct Tests {
    @MainActor static func main() async {
        let id = UUID()
        let session = SessionManager(id)
        let profile = ProfileViewModel(id)
        let bucket = BucketListStore(["JP"])
        let visited = TraveledStore(["NZ"])
        func set(_ country: String, _ kind: PlanningListKind, _ selected: Bool) async -> Bool {
            await profile.setCountryMembership(country, kind: kind, isSelected: selected, session: session, bucket: bucket, traveled: visited)
        }
        var ok = await set("NZ", .bucket, true)
        precondition(ok && bucket.ids == ["JP", "NZ"] && visited.ids == ["NZ"])
        ok = await set("JP", .bucket, true)
        precondition(ok && profile.calls == 1, "idempotent no-op")
        ok = await set("NZ", .visited, false)
        precondition(ok && visited.ids.isEmpty && bucket.ids.contains("NZ"))
        profile.fail = true
        ok = await set("DE", .visited, true)
        precondition(!ok && !visited.ids.contains("DE") && !profile.isSavingCountryMembership)
        profile.fail = false
        profile.isSavingCountryMembership = true
        let calls = profile.calls
        ok = await set("DE", .visited, true)
        precondition(!ok && profile.calls == calls, "concurrent write suppressed")
        profile.isSavingCountryMembership = false
        profile.afterWrite = { bucket.ids.insert("FR") }
        ok = await set("US", .bucket, true)
        precondition(ok && bucket.ids == ["JP", "NZ", "FR", "US"], "unrelated refresh preserved")
        profile.afterWrite = { session.userId = UUID() }
        ok = await set("DE", .visited, true)
        precondition(!ok && !visited.ids.contains("DE"), "account changed during write")
        profile.afterWrite = nil
        session.userId = nil
        let callsBeforeGuest = profile.calls
        ok = await set("DE", .visited, true)
        precondition(ok && visited.ids.contains("DE") && profile.calls == callsBeforeGuest, "guest uses local state")
        ok = await set("JP", .bucket, false)
        precondition(ok && !bucket.ids.contains("JP") && visited.ids.contains("DE"))
        // Historical memberships remain untouched when regular destinations change.
        bucket.ids.insert("BV")
        ok = await set("FR", .visited, true)
        precondition(ok && bucket.ids.contains("BV"))
        for archived in RestrictedTerritoryCatalog.ids {
            ok = await set(archived, .visited, true)
            precondition(!ok && !visited.ids.contains(archived))
        }
        ok = await set("BV", .bucket, false)
        precondition(ok && !bucket.ids.contains("BV"))
        print("PASS: new archive memberships blocked while existing memberships can be removed intentionally")
        print("PASS: explicit add/remove, independent lists, no-op, failed writes, busy lock, unrelated refresh, account switch, guest-only writes")
    }
}
'''
with tempfile.TemporaryDirectory() as tmp:
    src = Path(tmp) / "MembershipTests.swift"
    src.write_text(harness)
    executable = Path(tmp) / "membership-tests"
    subprocess.run(["swiftc", "-module-cache-path", str(Path(tmp) / "module-cache"), "-parse-as-library", str(src), "-o", str(executable)], check=True)
    subprocess.run([str(executable)], check=True)

catalog = ROOT / "apps/ios/TravelScoreriOS/App/Resources/Localizable.xcstrings"
import json
strings = json.loads(catalog.read_text())["strings"]
for key in ["planning.country_toggle.add_format", "planning.country_toggle.remove_format", "common.add", "common.clear", "common.cancel", "common.save", "feedback.error"]:
    assert len(strings[key]["localizations"]) >= 33, key
print("PASS: all shared membership/control strings use the existing localized catalog")

# Older SwiftUI runtimes reflect the stored async callback when presenting the
# picker. It must be explicitly actor-isolated (not nonisolated(nonsending)).
planner = (ROOT / "apps/ios/TravelScoreriOS/Features/Planning/PlanningView.swift").read_text()
assert "let onSave: @MainActor (Set<String>, Set<String>) async -> Bool" in planner
assert "onSave: @escaping @MainActor (Set<String>, Set<String>) async -> Bool" in planner
print("PASS: picker save callback is explicitly actor-isolated for older SwiftUI runtimes")
