#!/usr/bin/env python3
"""Exercise the production Swift read cache and localized formatter helpers on macOS."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
ios = root / "apps/ios/TravelScoreriOS"
planner = (ios / "Features/Planning/PlanningView.swift").read_text()
cache = planner[planner.index("private actor TripPlannerFetchCache"):planner.index("private struct TripPlannerSyncService")]
language = (ios / "Core/Services/LanguageRepository.swift").read_text()
formatters = language[language.index("enum AppDateFormatting"):language.index("final class LanguageRepository")]
test = r'''
@MainActor
final class Loader {
    var calls = 0
    func load() async throws -> [TripPlannerTrip] {
        calls += 1
        let value = calls
        try? await Task.sleep(for: .milliseconds(60))
        return [TripPlannerTrip(id: value)]
    }
}
@main struct Tests {
    @MainActor static func main() async throws {
        let cache = TripPlannerFetchCache()
        let a = UUID(), b = UUID()
        let loader = Loader()
        let load: @MainActor @Sendable () async throws -> [TripPlannerTrip] = { try await loader.load() }
        try await withThrowingTaskGroup(of: [TripPlannerTrip].self) { group in
            for _ in 0..<20 {
                group.addTask { try await cache.fetch(for: a, useCache: true, maxAge: 30, loader: load) }
            }
            for try await trips in group { precondition(trips == [.init(id: 1)]) }
        }
        precondition(loader.calls == 1)
        let warm = try await cache.fetch(for: a, useCache: true, maxAge: 30, loader: load)
        precondition(warm == [.init(id: 1)])
        let other = try await cache.fetch(for: b, useCache: true, maxAge: 30, loader: load)
        precondition(other == [.init(id: 2)])
        let old = Task { try await cache.fetch(for: a, useCache: false, maxAge: 30, loader: load) }
        while loader.calls < 3 { await Task.yield() }
        await cache.invalidate(userIds: [a])
        let fresh = try await cache.fetch(for: a, useCache: true, maxAge: 30, loader: load)
        precondition(fresh == [.init(id: 4)])
        do { _ = try await old.value; fatalError("invalidated request returned") }
        catch is CancellationError {}
        let saved = try await cache.fetch(for: a, useCache: true, maxAge: 30, loader: load)
        precondition(saved == fresh && loader.calls == 4)
        print("PASS: 20 concurrent trip reads → 1 load; force refresh, isolated users, in-flight invalidation.")

        let date = Date(timeIntervalSince1970: 1700000000)
        for id in ["en_US", "es_ES", "ar_EG", "ja_JP", "fr_FR", "en_US"] {
            AppDisplayLocale.current = Locale(identifier: id)
            let expectedDate = DateFormatter()
            expectedDate.locale = AppDisplayLocale.current
            expectedDate.calendar = .autoupdatingCurrent
            expectedDate.timeZone = .autoupdatingCurrent
            expectedDate.dateStyle = .medium
            expectedDate.timeStyle = .none
            precondition(AppDateFormatting.dateString(from: date) == expectedDate.string(from: date))
            let expectedNumber = NumberFormatter()
            expectedNumber.locale = AppDisplayLocale.current
            expectedNumber.numberStyle = .decimal
            expectedNumber.maximumFractionDigits = 0
            expectedNumber.minimumFractionDigits = 0
            precondition(AppNumberFormatting.integerString(123456) == expectedNumber.string(from: 123456))
            precondition(AppNumberFormatting.localizedDigits(in: "123") ==
              (1...3).map { expectedNumber.string(from: NSNumber(value: $0))! }.joined())
        }
        precondition(AppDateFormatting.localizedDisplayDate(from: "2026-12-23T15:12:13.000Z") != nil)
        precondition(AppDateFormatting.localizedDisplayDate(from: "") == nil)
        print("PASS: cached date/number formatting matches Foundation across locale changes and parses ISO dates.")
    }
}
'''
with tempfile.TemporaryDirectory(prefix="travel-swift-performance-") as folder:
    source = Path(folder) / "Tests.swift"
    source.write_text("import Foundation\nstruct TripPlannerTrip: Sendable, Equatable { let id: Int }\n"
                      "enum AppDisplayLocale { static var current = Locale(identifier: \"en_US\"); "
                      "static var numberFormattingLocale: Locale { current } }\n" + cache + formatters + test)
    binary = Path(folder) / "tests"
    subprocess.run(["swiftc", "-swift-version", "5", "-module-cache-path", str(Path(folder) / "module-cache"), "-parse-as-library", str(source), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
