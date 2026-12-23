#!/usr/bin/env python3
"""Run focused Foundation-only assertions against the actual Swift finance helpers."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
models = (root / "apps/ios/TravelScoreriOS/Features/Profile/Settings/ProfileSettingsModels.swift").read_text()
planning = (root / "apps/ios/TravelScoreriOS/Features/Planning/PlanningView.swift").read_text()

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
enum TripPlannerExpenseCategory: String, Codable { case other }
enum TripPlannerExpensePaymentMethod: String, Codable { case manual }
enum TripPlannerExpenseSplitMode: String, Codable { case everyone }
extension KeyedDecodingContainer {
    func decodeFlexibleDate(forKey key: Key) throws -> Date { try decode(Date.self, forKey: key) }
    func decodeFlexibleDateIfPresent(forKey key: Key) throws -> Date? { try decodeIfPresent(Date.self, forKey: key) }
}
""" + planning[planning.index("struct TripPlannerChecklistReceipt:"):planning.index("struct TripPlannerPackingEntry:")] + planning[planning.index("struct TripPlannerExpenseShare:"):planning.index("struct TripPlannerTrip:")] + "\n" + planning[
    planning.index("private extension TripPlannerExpense {"):planning.index("    var payerShare:", planning.index("private extension TripPlannerExpense {"))
] + "}\n" + """
func close(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 0.000001 }
let snapshot = ExchangeRateSnapshot(baseCurrencyCode: "USD", publishedAt: nil, fetchedAt: Date(), rates: ["USD": 1, "NZD": 1.7, "EUR": 0.92])
assert(close(CurrencyConversion.convert(105, from: "USD", to: "NZD", snapshot: snapshot)!, 178.5))
assert(close(CurrencyConversion.convert(178.5, from: "NZD", to: "USD", snapshot: snapshot)!, 105))
assert(CurrencyConversion.convert(105, from: "USD", to: "NZD", snapshot: nil) == nil)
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
with tempfile.TemporaryDirectory() as directory:
    path = Path(directory) / "main.swift"
    path.write_text(source)
    subprocess.run(["swift", "-module-cache-path", directory, str(path)], check=True)
