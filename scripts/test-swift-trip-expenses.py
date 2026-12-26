#!/usr/bin/env python3
"""Run focused Foundation-only assertions against the actual Swift finance helpers."""
from pathlib import Path
import subprocess
import tempfile
import csv
import io
import json
import sys

root = Path(__file__).resolve().parents[1]
models = (root / "apps/ios/TravelScoreriOS/Features/Profile/Settings/ProfileSettingsModels.swift").read_text()
planning = (root / "apps/ios/TravelScoreriOS/Features/Planning/PlanningView.swift").read_text()
export = (root / "apps/ios/TravelScoreriOS/Features/Planning/TripPlannerExpenseExport.swift").read_text()

def section(start, end):
    return models[models.index(start):models.index(end, models.index(start))]

# The actual app's currency catalog includes SwiftUI assets and localized names.
# The supported-code stub isolates conversion from those display dependencies.
source = """import Foundation
enum AppDisplayLocale { static let current = Locale(identifier: "en_US_POSIX") }
enum AppCurrencyCatalog {
    static func isSupported(_ code: String) -> Bool { ["USD", "NZD", "EUR", "JPY", "OMR"].contains(code) }
    static func symbol(for code: String, locale: Locale) -> String { "$" }
    static func normalizedCode(_ code: String?) -> String? { code }
""" + section("    static func minorUnitDigits", "    static func officialSymbolAssetName") + "}\n" + section(
    "struct ExchangeRateSnapshot:", "enum AppCurrencyCatalog"
) + section("enum AppCurrencyFormatter", "struct AppCurrencyAmountLabel: View") + section(
    "struct TripPlannerLockedExpenseRate", "private struct PublicExchangeRatePayload"
) + """
enum TripPlannerChecklistCategory: String, Codable { case accommodation, attractionTickets, transportBooking, reservation, visa, insurance, packing, custom }
enum TripPlannerExpenseCategory: String, Codable { case accommodation, other }
enum TripPlannerExpensePaymentMethod: String, Codable { case manual }
enum TripPlannerExpenseSplitMode: String, Codable { case everyone }
extension KeyedDecodingContainer {
    func decodeFlexibleDate(forKey key: Key) throws -> Date { try decode(Date.self, forKey: key) }
    func decodeFlexibleDateIfPresent(forKey key: Key) throws -> Date? { try decodeIfPresent(Date.self, forKey: key) }
}
""" + planning[planning.index("struct TripPlannerChecklistReceipt:"):planning.index("struct TripPlannerPackingEntry:")] + planning[planning.index("struct TripPlannerExpenseShare:"):planning.index("struct TripPlannerTrip:")] + "\n" + planning[
    planning.index("private extension TripPlannerExpense {"):planning.index("    func matchesChecklistItem(", planning.index("private extension TripPlannerExpense {"))
] + "}\n" + """
func close(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 0.000001 }
let snapshot = ExchangeRateSnapshot(baseCurrencyCode: "USD", publishedAt: nil, fetchedAt: Date(), rates: ["USD": 1, "NZD": 1.7, "EUR": 0.92])
assert(close(CurrencyConversion.convert(105, from: "USD", to: "NZD", snapshot: snapshot)!, 178.5))
assert(close(CurrencyConversion.convert(178.5, from: "NZD", to: "USD", snapshot: snapshot)!, 105))
assert(CurrencyConversion.convert(105, from: "USD", to: "NZD", snapshot: nil) == nil)
let unavailableDisplay = CurrencyConversion.displayFromUSD(105, to: "NZD", snapshot: nil)
assert(unavailableDisplay.amount == 105 && unavailableDisplay.currencyCode == "USD")
let availableDisplay = CurrencyConversion.displayFromUSD(105, to: "NZD", snapshot: snapshot)
assert(close(availableDisplay.amount, 178.5) && availableDisplay.currencyCode == "NZD")
let missingRate = CurrencyConversion.displayFromUSD(105, to: "JPY", snapshot: snapshot)
assert(missingRate.amount == 105 && missingRate.currencyCode == "USD")

assert(CurrencyConversion.convert(105, from: "USD", to: "USD", snapshot: nil) == 105)
assert(CurrencyConversion.convert(105, from: "USD", to: "OMR", snapshot: snapshot) == nil)
// Two receipts with different immutable rates remain independent after a new daily rate.
let oldRate = TripPlannerLockedExpenseRate(currencyCode: "NZD", usdPerUnit: 0.6, source: "Previously saved")
let newRate = TripPlannerLockedExpenseRate(currencyCode: "NZD", usdPerUnit: 0.65, source: "Manual expense rate")
let refreshed = ExchangeRateSnapshot(baseCurrencyCode: "USD", publishedAt: nil, fetchedAt: Date(), rates: ["USD": 1, "NZD": 1.9])
assert(close(TripPlannerLockedExpenseRate.convertToUSD(amount: 180, rate: oldRate.usdPerUnit)!, 108))
assert(close(TripPlannerLockedExpenseRate.convertToUSD(amount: 180, rate: newRate.usdPerUnit)!, 117))
assert(close(CurrencyConversion.convert(108, from: "USD", to: "NZD", snapshot: refreshed)!, 205.2))
assert(close(TripPlannerLockedExpenseRate.convertToUSD(amount: 180, rate: oldRate.usdPerUnit)!, 108))
assert(TripPlannerLockedExpenseRate.convertToUSD(amount: 180, rate: 0) == nil)
assert(TripPlannerLockedExpenseRate.convertToUSD(amount: 180, rate: .infinity) == nil)
assert(TripPlannerExpenseMath.equalShares(amount: 105, fractionDigits: 2, count: 2) == [52.5, 52.5])
let uneven = TripPlannerExpenseMath.equalShares(amount: 100.01, fractionDigits: 2, count: 3)
assert(uneven == [33.34, 33.34, 33.33])
assert(close(uneven.reduce(0, +), 100.01))
assert(TripPlannerExpenseMath.equalShares(amount: 100, fractionDigits: 0, count: 3) == [34, 33, 33])
assert(TripPlannerExpenseMath.equalShares(amount: 1.001, fractionDigits: 3, count: 2) == [0.501, 0.5])
assert(TripPlannerExpenseMath.equalShares(amount: .infinity, fractionDigits: 2, count: 2).isEmpty)
assert(TripPlannerExpenseMath.equalShares(amount: 10, fractionDigits: 2, count: 0).isEmpty)
assert(AppCurrencyFormatter.editableText(amount: 1.001, currencyCode: "OMR") == "1.001")
assert(AppCurrencyFormatter.editableText(amount: 105, currencyCode: "USD") == "105.00")
assert(AppCurrencyFormatter.editableText(amount: 105, currencyCode: "JPY") == "105")
assert(AppCurrencyFormatter.string(amount: 1.001, currencyCode: "OMR").contains("1.001"))
let payerID = UUID().uuidString
let friendID = UUID().uuidString
let thirdID = UUID().uuidString
let payerShare = TripPlannerExpenseShare(participantId: payerID, participantName: "Payer", participantUsername: nil, amountOwed: 20, isPaid: true, paymentMethod: .manual)
let friendShare = TripPlannerExpenseShare(participantId: friendID, participantName: "Friend", participantUsername: nil, amountOwed: 20, isPaid: false, paymentMethod: nil)
let thirdShare = TripPlannerExpenseShare(participantId: thirdID, participantName: "Third", participantUsername: nil, amountOwed: 20, isPaid: false, paymentMethod: nil)
let expense = TripPlannerExpense(entryCurrencyCode: "NZD", originalAmount: 100, chargedAmount: 60, chargedCurrencyCode: "USD", ledgerExchangeRate: 1, ledgerExchangeRateSource: "USD charge", title: "Test", totalAmount: 60, paidById: payerID, paidByName: "Payer", paidByUsername: nil, splitMode: .everyone, participantIds: [payerID, friendID, thirdID], participantNames: ["Payer", "Friend", "Third"], shares: [payerShare, friendShare, thirdShare])
// A stay assignment changes only booking metadata, never the payment or split.
let booking = TripPlannerExpense(category: .accommodation, entryCurrencyCode: "NZD",
    originalAmount: 47, title: "Christchurch hostel", totalAmount: 27.52,
    paidById: payerID, paidByName: "Payer", paidByUsername: nil, splitMode: .everyone,
    participantIds: [payerID, friendID], participantNames: ["Payer", "Friend"],
    shares: [payerShare, friendShare])
let nights: Set<String> = ["2026-12-10", "2026-12-11"]
let assigned = booking.withAccommodationNights(nights)
assert(assigned.accommodationNightKeys == ["2026-12-10", "2026-12-11"])
assert(assigned.withAccommodationNights([]) == booking)
// One-night unlink and undo preserve all other nights and every payment field.
let remaining = TripPlannerAccommodationNights.setting("2026-12-10", linked: false, in: nights)
assert(remaining == ["2026-12-11"])
let unlinked = assigned.withAccommodationNights(remaining)
assert(unlinked.withAccommodationNights([]) == booking)
assert(unlinked.withAccommodationNights(TripPlannerAccommodationNights.setting("2026-12-10", linked: true, in: remaining)) == assigned)
assert(TripPlannerAccommodationNights.setting("2026-12-10", linked: false, in: remaining) == remaining)
let defaultStayTitles: Set<String> = ["Accommodation", "Alojamiento"]
let blankAccommodation = TripPlannerChecklistItem(category: .accommodation, title: "Accommodation")
assert(TripPlannerAccommodationNights.isEmptyPlaceholder(blankAccommodation, defaultTitles: defaultStayTitles))
assert(TripPlannerAccommodationNights.isEmptyPlaceholder(blankAccommodation.updatedTitle("Alojamiento"), defaultTitles: defaultStayTitles))
assert(!TripPlannerAccommodationNights.isEmptyPlaceholder(blankAccommodation.updatedNotes("Check in at 3"), defaultTitles: defaultStayTitles))
assert(!TripPlannerAccommodationNights.isEmptyPlaceholder(blankAccommodation.updatedTitle("My hotel"), defaultTitles: defaultStayTitles))
assert(!TripPlannerAccommodationNights.isEmptyPlaceholder(blankAccommodation.updatedExpenseLink(expenseId: booking.id, amount: booking.totalAmount, currencyCode: "NZD", date: booking.date), defaultTitles: defaultStayTitles))
assert(!TripPlannerAccommodationNights.isEmptyPlaceholder(blankAccommodation.updatedCompletion(isCompleted: true, actorId: nil, actorName: "Test"), defaultTitles: defaultStayTitles))

assert(expense.withAccommodationNights(nights) == expense)
assert(assigned.withSettlement(for: [friendShare.id], paid: true).accommodationNightKeys == assigned.accommodationNightKeys)
let encodedBooking = try! JSONEncoder().encode(assigned)
assert(try! JSONDecoder().decode(TripPlannerExpense.self, from: encodedBooking) == assigned)
let legacy = try! JSONEncoder().encode(booking)
assert(try! JSONDecoder().decode(TripPlannerExpense.self, from: legacy) == booking)
let latest = booking.withSettlement(for: [friendShare.id], paid: true)
let merged = TripPlannerAccommodationNights.applying(
    [booking.id: nights, expense.id: nights, UUID(): nights],
    to: [latest, expense], validKeys: ["2026-12-11"])
assert(merged.count == 2 && merged[1] == expense)
assert(merged[0].accommodationNightKeys == ["2026-12-11"])
assert(merged[0].withAccommodationNights([]) == latest)
assert(TripPlannerAccommodationNights.key(for: Date(timeIntervalSince1970: 0), timeZone: TimeZone(secondsFromGMT: 0)!) == "1970-01-01")
assert(TripPlannerAccommodationNights.key(for: Date(timeIntervalSince1970: 0), timeZone: TimeZone(secondsFromGMT: -3600)!) == "1969-12-31")
// A check-out date is not an additional night. Calendar-day arithmetic handles DST.
var ny = Calendar(identifier: .gregorian)
ny.timeZone = TimeZone(identifier: "America/New_York")!
let startStay = TripPlannerAccommodationNights.date(for: "2026-03-07", calendar: ny)!
let endStay = TripPlannerAccommodationNights.date(for: "2026-03-10", calendar: ny)!
assert(TripPlannerAccommodationNights.range(from: startStay, to: endStay, calendar: ny) == ["2026-03-07", "2026-03-08", "2026-03-09"])
assert(TripPlannerAccommodationNights.range(from: startStay, to: startStay, calendar: ny).isEmpty)
assert(TripPlannerAccommodationNights.range(from: endStay, to: startStay, calendar: ny).isEmpty)
assert(TripPlannerAccommodationNights.date(for: "2026-02-30", calendar: ny) == nil)
assert(TripPlannerAccommodationNights.applying([booking.id: nights], to: [booking])[0] == assigned)
// Adding dates through the expense editor survives its refresh merge, and a settlement made concurrently is preserved.
let concurrentDateEdit = TripPlannerAccommodationNights.preservingConcurrentEdits(baseline: booking, edited: assigned, latest: latest)
assert(concurrentDateEdit == latest.withAccommodationNights(nights))
let concurrentSettlement = TripPlannerAccommodationNights.preservingConcurrentEdits(baseline: booking, edited: latest, latest: assigned)
assert(concurrentSettlement == latest.withAccommodationNights(nights))
let clearedStay = TripPlannerAccommodationNights.preservingConcurrentEdits(baseline: assigned, edited: booking, latest: latest.withAccommodationNights(nights))
assert(clearedStay == latest)


// Exact receipts must never inherit a reporting currency or a live rate.
assert(expense.receiptDisplay(snapshot: snapshot) == TripPlannerReceiptDisplay(currencyCode: "NZD", amount: 100, kind: .recorded))
assert(expense.receiptDisplay(snapshot: refreshed) == expense.receiptDisplay(snapshot: snapshot))
assert(expense.recordedShareDisplay(20).amount == 20 && expense.recordedShareDisplay(20).currencyCode == "USD")
// Row avatars represent actual expense sharers, not everyone on the trip, and omit the payer.
assert(expense.otherParticipantShares.map(\.participantId) == [friendID, thirdID])
let avatarSettled = expense.withSettlement(for: [friendShare.id], paid: true)
assert(avatarSettled.otherParticipantShares.map(\.isPaid) == [true, false])
func legacy(_ code: String?) -> TripPlannerExpense {
    TripPlannerExpense(entryCurrencyCode: code, title: "Legacy", totalAmount: 60, paidById: payerID,
        paidByName: "Payer", paidByUsername: nil, splitMode: .everyone, participantIds: [payerID, friendID, thirdID],
        participantNames: ["Payer", "Friend", "Third"], shares: [payerShare, friendShare, thirdShare])
}
let oldNZD = legacy("NZD")
let oldUSD = legacy("USD")
let oldUnknown = legacy(nil)
assert(oldNZD.receiptDisplay(snapshot: snapshot).kind == .estimated)
assert(oldNZD.receiptDisplay(snapshot: snapshot).currencyCode == "NZD")
assert(close(oldNZD.receiptDisplay(snapshot: snapshot).amount!, 102))
assert(close(oldNZD.receiptDisplay(snapshot: refreshed).amount!, 114))
assert(oldNZD.receiptDisplay(snapshot: nil) == TripPlannerReceiptDisplay(currencyCode: "NZD", amount: nil, kind: .amountUnavailable))
assert(oldNZD.originalAmount == nil && oldNZD.totalAmount == 60)
assert(oldUSD.receiptDisplay(snapshot: refreshed) == TripPlannerReceiptDisplay(currencyCode: "USD", amount: 60, kind: .recorded))
assert(oldUnknown.receiptDisplay(snapshot: refreshed).kind == .currencyUnknown)
// The single-price editor never rewrites old receipt codes, values, or
// charges on a metadata-only save. Entering a historical exact amount is
// distinguishable from accepting a non-editable estimate.
assert(expense.hasUnchangedEntryPrice(amount: 100, currencyCode: "NZD", isEmpty: false))
assert(!expense.hasUnchangedEntryPrice(amount: 101, currencyCode: "NZD", isEmpty: false))
assert(!expense.hasUnchangedEntryPrice(amount: 100, currencyCode: "USD", isEmpty: false))
assert(oldNZD.hasUnchangedEntryPrice(amount: nil, currencyCode: "NZD", isEmpty: true))
assert(!oldNZD.hasUnchangedEntryPrice(amount: nil, currencyCode: "USD", isEmpty: true))
assert(!oldNZD.hasUnchangedEntryPrice(amount: 102, currencyCode: "NZD", isEmpty: false))
assert(oldNZD.restoresMissingReceipt(amount: 102, currencyCode: "NZD"))
assert(!oldNZD.restoresMissingReceipt(amount: 102, currencyCode: "USD"))
assert(oldUSD.hasUnchangedEntryPrice(amount: 60, currencyCode: "USD", isEmpty: false))
assert(oldUnknown.hasUnchangedEntryPrice(amount: nil, currencyCode: "USD", isEmpty: true))
assert(!oldUnknown.restoresMissingReceipt(amount: 60, currencyCode: "USD"))
assert(!expense.restoresMissingReceipt(amount: 101, currencyCode: "NZD"))
let oldSettled = oldNZD.withSettlement(for: [friendShare.id], paid: true)
assert(oldSettled.originalAmount == nil && oldSettled.entryCurrencyCode == "NZD" && oldSettled.totalAmount == 60)
let receipt = expense.checklistReceipt!
let checklist = TripPlannerChecklistItem(category: .accommodation, title: "Camp", linkedExpenseId: expense.id, linkedExpenseAmount: 60, linkedExpenseCurrencyCode: "NZD", linkedExpenseReceipt: receipt)
assert(checklist.updatedNotes("new note").linkedExpenseReceipt == receipt)
assert(checklist.updatedTitle("new title").linkedExpenseReceipt == receipt)
assert(checklist.updatedExpenseLink(expenseId: expense.id, amount: 60, currencyCode: "NZD", date: Date()).linkedExpenseReceipt == receipt)
assert(checklist.updatedExpenseLink(expenseId: expense.id, amount: nil, currencyCode: "NZD", date: nil).linkedExpenseReceipt == nil)
assert(checklist.duplicatedForNewChecklistEntry().linkedExpenseReceipt == nil)
let encoded = try JSONEncoder().encode(checklist)
let decoded = try JSONDecoder().decode(TripPlannerChecklistItem.self, from: encoded)
assert(decoded.linkedExpenseReceipt == receipt)
let encodedExpense = try JSONEncoder().encode(expense)
let decodedExpense = try JSONDecoder().decode(TripPlannerExpense.self, from: encodedExpense)
assert(decodedExpense.receiptDisplay(snapshot: refreshed) == expense.receiptDisplay(snapshot: snapshot))
let settled = expense.withSettlement(for: [friendShare.id], paid: true)
assert(settled.shares[1].isPaid && settled.shares[1].paymentMethod == .manual)
assert(!settled.shares[2].isPaid && settled.shares[0].isPaid)
assert(settled.id == expense.id && settled.totalAmount == expense.totalAmount && settled.originalAmount == expense.originalAmount && settled.ledgerExchangeRate == expense.ledgerExchangeRate)
let reopened = settled.withSettlement(for: [friendShare.id, payerShare.id], paid: false)
assert(!reopened.shares[1].isPaid && reopened.shares[1].paymentMethod == nil)
assert(reopened.shares[0].isPaid && !reopened.shares[2].isPaid)
print("PASS: currency labels, precision, independent locked rates, reporting conversion, unavailable FX, exact splits, isolated settlement changes, original receipt currency, metadata-only edit detection, historical estimates, and checklist persistence")
"""

source += "\n" + export + """
let exportDate = Date(timeIntervalSince1970: 1736121600)
let unpaidUSD = TripPlannerExpenseShare(participantId: friendID, participantName: "Friend", participantUsername: nil, amountOwed: 33.302735981628736)
let recovered = TripPlannerExpense(entryCurrencyCode: "NZD", originalAmount: 124.37,
    ledgerExchangeRate: 66.60547196325747 / 124.37, ledgerExchangeRateSource: "Recovered from recorded USD value",
    title: "  =1+1, \\"quoted\\"\\nلمى 🐧", totalAmount: 66.60547196325747,
    paidById: payerID, paidByName: "Payer", paidByUsername: nil, splitMode: .everyone, date: exportDate,
    participantIds: [payerID, friendID], participantNames: ["Payer", "Friend"], shares: [unpaidUSD])
let onlyFriend = TripPlannerExpense(entryCurrencyCode: "USD", title: "Friend only", totalAmount: 25,
    paidById: payerID, paidByName: "Payer", paidByUsername: nil, splitMode: .everyone, date: exportDate,
    participantIds: [friendID], participantNames: ["Friend"],
    shares: [TripPlannerExpenseShare(participantId: friendID, participantName: "Friend", participantUsername: nil, amountOwed: 25, isPaid: true)])
let report = TripPlannerExpenseExportReport(tripTitle: "New Zealand / سفر", expenses: [recovered, onlyFriend, expense, oldNZD, oldUnknown],
    participantNames: [payerID: "Payer", friendID: "Friend", thirdID: "Third"],
    reportingCurrency: "NZD", snapshot: refreshed, generatedAt: exportDate,
    dateTimeZone: TimeZone(secondsFromGMT: 0)!,
    categoryName: { _ in "Other" }, payerShare: { $0.payerShare })
assert(report.entries.count == 5)
assert(close(report.totalUSD, 66.60547196325747 + 25 + 60 + 60 + 60))
assert(close(report.reportingRate, 1.9))
assert(close(report.balances.map(\\.ledgerUSD).reduce(0, +), 0))
let restoredExport = report.entries.first(where: { $0.expense.id == recovered.id })!
assert(restoredExport.receiptCurrency == "NZD" && restoredExport.receiptAmount == 124.37)
assert(restoredExport.receiptStatus == "Reconstructed")
assert(restoredExport.shares.count == 2 && restoredExport.shares.first!.isPayer && restoredExport.shares.first!.isPaid)
assert(close(restoredExport.openUSD, 33.302735981628736))
let soloBeneficiary = report.entries.first(where: { $0.expense.id == onlyFriend.id })!
assert(soloBeneficiary.shares.count == 1 && !soloBeneficiary.shares.first!.isPayer && soloBeneficiary.isSettled)
let unknownExport = report.entries.first(where: { $0.expense.id == oldUnknown.id })!
assert(unknownExport.receiptCurrency.isEmpty && unknownExport.receiptAmount == nil)
let legacyExport = report.entries.first(where: { $0.expense.id == oldNZD.id })!
assert(legacyExport.receiptStatus == "Estimated" && close(legacyExport.receiptAmount!, 114))
let legacyNoRate = TripPlannerExpenseExportReport(tripTitle: "Test", expenses: [oldNZD],
    participantNames: [:], reportingCurrency: "NZD", snapshot: nil, categoryName: { _ in "Other" }, payerShare: { $0.payerShare })
assert(legacyNoRate.reportingCurrency == "USD" && legacyNoRate.reportingRate == 1)
assert(legacyNoRate.entries[0].receiptAmount == nil && legacyNoRate.entries[0].receiptCurrency == "NZD")
assert(!TripPlannerExpenseExportReport.filenameStem(for: "../A/B").contains("/"))
assert(!TripPlannerExpenseExportReport.filenameStem(for: "../A/B").contains(".."))
assert(TripPlannerExpenseExportReport.filenameStem(for: "") == "Trip - Expenses")
try report.csvData().write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
if CommandLine.arguments.count > 3 {
    let resources = CommandLine.arguments[2]
    let codes = CommandLine.arguments[3].split(separator: ",").map(String.init)
    for code in codes {
        let bundle = Bundle(path: resources + "/" + code + ".lproj")!
        let locale = Locale(identifier: code)
        let localization = TripPlannerExportLocalization(bundle: bundle, locale: locale)
        let translated = TripPlannerExpenseExportReport(tripTitle: "New Zealand / سفر",
            expenses: [recovered, onlyFriend, expense, oldNZD, oldUnknown],
            participantNames: [payerID: "Payer", friendID: "Friend", thirdID: "Third"],
            reportingCurrency: "NZD", snapshot: refreshed, generatedAt: exportDate,
            dateTimeZone: TimeZone(secondsFromGMT: 0)!, localization: localization,
            categoryName: { _ in localization.app("category.other", "Other") }, payerShare: { $0.payerShare })
        assert(translated.totalUSD == report.totalUSD && translated.reportingCurrency == report.reportingCurrency)
        assert(translated.isoDate(exportDate) == "2025-01-06")
        let restored = translated.entries.first(where: { $0.expense.id == recovered.id })!
        assert(restored.receiptAmount == 124.37 && restored.receiptCurrency == "NZD")
        if code == "es" {
            assert(localization.text("PDF report") == "Informe PDF")
            assert(translated.receiptStatus(restored) == "Reconstruido")
            assert(translated.shareStatus(restored.shares.first!) == "Pagado (parte propia)")
            assert(translated.date(exportDate) != report.date(exportDate))
            assert(translated.rateDescription.contains("Tipo de cambio del informe"))
            assert(TripPlannerExpenseExportReport.filenameStem(for: "Trip", localization: localization) == "Trip - Gastos")
        }
        try translated.csvData().write(to: URL(fileURLWithPath: resources + "/" + code + ".csv"))
    }
}
print("PASS: export uses original currencies, independent reporting rate, legacy receipt status, exact ledger balances, payer inference, settlement and safe filename")
"""
with tempfile.TemporaryDirectory() as directory:
    path = Path(directory) / "main.swift"
    path.write_text(source)
    if "--typecheck-ios" in sys.argv:
        sdk = subprocess.check_output(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"], text=True).strip()
        subprocess.run(["xcrun", "swiftc", "-typecheck", "-target", "arm64-apple-ios17.0-simulator",
                        "-sdk", sdk, "-module-cache-path", directory, str(path)], check=True)
        print("PASS: export UIKit PDF and SwiftUI share-sheet helpers typecheck for iOS 17")
    csv_path = Path(directory) / "expense-report.csv"
    resources = root / "apps/ios/TravelScoreriOS/App/Resources"
    catalog = json.loads((resources / "TripExpenseExport.xcstrings").read_text())["strings"]
    app_catalog = json.loads((resources / "Localizable.xcstrings").read_text())["strings"]
    languages = sorted(app_catalog["trip_planner.expenses.title"]["localizations"])
    assert len(languages) > 25
    for key, item in catalog.items():
        assert sorted(item["localizations"]) == languages, key
        assert all(v["stringUnit"]["value"].strip() and v["stringUnit"]["state"] == "translated"
                   for v in item["localizations"].values()), key
    # Test the actual catalog via Foundation. Xcode's catalog compiler also
    # validates structure; the .strings fixtures mirror its normal output.
    bundle_dir = Path(directory) / "localizations.bundle"
    bundle_dir.mkdir()
    for language in languages:
        lproj = bundle_dir / (language + ".lproj")
        lproj.mkdir()
        for table, strings in [("TripExpenseExport", catalog), ("Localizable", app_catalog)]:
            values = {k: v["localizations"][language]["stringUnit"]["value"] for k, v in strings.items()
                      if "stringUnit" in v.get("localizations", {}).get(language, {})}
            import plistlib
            (lproj / (table + ".strings")).write_bytes(plistlib.dumps(values, fmt=plistlib.FMT_BINARY))
    subprocess.run(["swift", "-module-cache-path", directory, str(path), str(csv_path), str(bundle_dir), ",".join(languages)], check=True)
    for language in languages:
        content = (bundle_dir / (language + ".csv")).read_bytes().decode("utf-8-sig")
        localized_rows = list(csv.reader(io.StringIO(content, newline="")))
        assert len(localized_rows) == 6 and all(len(row) == 20 for row in localized_rows), language
        header = localized_rows[0]
        assert header[5] == catalog["Original amount"]["localizations"][language]["stringUnit"]["value"], language
        restored = next(row for row in localized_rows[1:] if row[6] == "NZD" and row[5] == "124.37")
        assert restored[7] == catalog["Reconstructed"]["localizations"][language]["stringUnit"]["value"], language
        assert restored[19] == catalog["Recovered from recorded USD value"]["localizations"][language]["stringUnit"]["value"], language
        assert restored[12] == catalog["Open"]["localizations"][language]["stringUnit"]["value"], language
        assert float(restored[10]) == 66.60547196325747, language
        assert restored[1] == "2025-01-06", language
        assert "لمى 🐧" in restored[2], language
    print(f"PASS: all {len(languages)} app languages have complete export translations and localized CSVs; exact amounts and ISO dates preserved")
    raw = csv_path.read_bytes()
    assert raw.startswith(b"\xef\xbb\xbf")
    rows = list(csv.DictReader(io.StringIO(raw.decode("utf-8-sig"), newline="")))
    assert len(rows) == 5
    restored = next(row for row in rows if row["Original amount status"] == "Reconstructed")
    assert restored["Expense"] == "'  =1+1, \"quoted\"\nلمى 🐧"
    assert restored["Original amount"] == "124.37" and restored["Original currency"] == "NZD"
    assert float(restored["Ledger total (USD)"]) == 66.60547196325747
    assert restored["Settlement status"] == "Open" and "Paid (own share)" in restored["Split details"]
    assert all(row["Reporting currency"] == "NZD" for row in rows)
    assert any(row["Original amount status"] == "Original currency unknown" and not row["Original amount"] for row in rows)
    assert abs(sum(float(row["Ledger total (USD)"]) for row in rows) - (66.60547196325747 + 25 + 60 + 60 + 60)) < 1e-9
    assert all(None not in row for row in rows)
    print("PASS: CSV round-trip, UTF-8/Arabic/emoji, escaped commas/quotes/newlines, formula safety, numeric totals and one row per expense")
