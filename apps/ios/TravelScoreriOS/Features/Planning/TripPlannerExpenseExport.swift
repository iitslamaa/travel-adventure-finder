import Foundation

/// Export copy comes from the same bundle localization as the SwiftUI app.
struct TripPlannerExportLocalization {
    let bundle: Bundle
    let locale: Locale

    init(bundle: Bundle = .main, locale: Locale = AppDisplayLocale.current) {
        self.bundle = bundle
        self.locale = locale
    }

    func text(_ key: String) -> String {
        bundle.localizedString(forKey: key, value: key, table: "TripExpenseExport")
    }

    func app(_ key: String, _ fallback: String) -> String {
        bundle.localizedString(forKey: "trip_planner.expenses." + key, value: fallback, table: nil)
    }

    func number(_ value: Int) -> String {
        AppCurrencyFormatter.numberText(amount: Double(value), locale: locale, maximumFractionDigits: 0)
    }
}

/// An immutable, read-only snapshot of the expense editor. USD is the stored
/// ledger; the selected reporting currency is a presentation-only conversion.
struct TripPlannerExpenseExportReport {
    struct Share {
        let participantID: String
        let name: String
        let ledgerUSD: Double
        let amount: Double
        let currencyCode: String
        let isPayer: Bool
        let isPaid: Bool

        var status: String {
            if isPayer { return "Paid (own share)" }
            return isPaid ? "Paid" : "Unpaid"
        }
    }

    struct Entry {
        let expense: TripPlannerExpense
        let category: String
        let payer: String
        let receipt: TripPlannerReceiptDisplay
        let shares: [Share]

        var isSettled: Bool { shares.allSatisfy(\.isPaid) }
        var openUSD: Double {
            shares.filter { !$0.isPaid && !$0.isPayer }.reduce(0) { $0 + $1.ledgerUSD }
        }

        // Unknown original currency is not silently relabeled as USD;
        // the canonical ledger amount has its own column.
        var receiptCurrency: String { receipt.kind == .currencyUnknown ? "" : receipt.currencyCode }
        var receiptAmount: Double? { receipt.kind == .currencyUnknown ? nil : receipt.amount }
        var receiptStatus: String {
            switch receipt.kind {
            case .recorded:
                return expense.ledgerExchangeRateSource == "Recovered from recorded USD value" ? "Reconstructed" : "Recorded"
            case .estimated: return "Estimated"
            case .amountUnavailable: return "Original amount unavailable"
            case .currencyUnknown: return "Original currency unknown"
            }
        }
    }

    struct Balance {
        let name: String
        let ledgerUSD: Double
    }

    let tripTitle: String
    let generatedAt: Date
    let entries: [Entry]
    let balances: [Balance]
    let reportingCurrency: String
    let reportingRate: Double
    let reportingRateDate: Date?
    let dateTimeZone: TimeZone
    let localization: TripPlannerExportLocalization

    init(
        tripTitle: String,
        expenses: [TripPlannerExpense],
        participantNames: [String: String],
        reportingCurrency: String,
        snapshot: ExchangeRateSnapshot?,
        generatedAt: Date = Date(),
        dateTimeZone: TimeZone = .current,
        localization: TripPlannerExportLocalization = .init(),
        categoryName: (TripPlannerExpense) -> String,
        payerShare: (TripPlannerExpense) -> TripPlannerExpenseShare?
    ) {
        self.tripTitle = tripTitle
        self.generatedAt = generatedAt
        self.dateTimeZone = dateTimeZone
        self.localization = localization
        let rate = CurrencyConversion.convert(1, from: "USD", to: reportingCurrency, snapshot: snapshot)
        if let rate, rate.isFinite, rate > 0 {
            self.reportingCurrency = reportingCurrency.uppercased()
            self.reportingRate = rate
        } else {
            self.reportingCurrency = "USD"
            self.reportingRate = 1
        }
        self.reportingRateDate = self.reportingCurrency == "USD" ? nil : snapshot.map { $0.publishedAt ?? $0.fetchedAt }

        var names: [String: String] = [:]
        var net: [String: Double] = [:]
        for (id, name) in participantNames {
            names[id.lowercased()] = name
            net[id.lowercased()] = 0
        }

        func displayName(id: String, fallback: String, username: String?) -> String {
            for candidate in [names[id.lowercased()], fallback, username] {
                guard let candidate else { continue }
                let value = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty && !["null", "(null)", "nil", "<null>"].contains(value.lowercased()) {
                    return value
                }
            }
            return localization.text("Traveler")
        }

        var rows: [Entry] = []
        for expense in expenses.sorted(by: {
            if $0.date != $1.date { return $0.date < $1.date }
            return $0.id.uuidString < $1.id.uuidString
        }) {
            let payerID = expense.paidById.lowercased()
            let payerName = displayName(id: payerID, fallback: expense.paidByName, username: expense.paidByUsername)
            names[payerID] = payerName
            net[payerID, default: 0] += 0

            // Do not invent a payer's share when the payer wasn't a
            // beneficiary. Use the app's legacy payer-share inference.
            var allShares = expense.shares.filter { $0.participantId.lowercased() != payerID }
            if let ownShare = payerShare(expense) {
                allShares.insert(ownShare, at: 0)
            }

            let shares: [Share] = allShares.map { share in
                let id = share.participantId.lowercased()
                let isPayer = id == payerID
                let name = displayName(id: id, fallback: share.participantName, username: share.participantUsername)
                names[id] = name
                net[id, default: 0] += 0
                if !isPayer && !share.isPaid {
                    net[payerID, default: 0] += share.amountOwed
                    net[id, default: 0] -= share.amountOwed
                }
                let displayed = expense.recordedShareDisplay(share.amountOwed)
                return Share(participantID: id, name: name, ledgerUSD: share.amountOwed,
                             amount: displayed.amount, currencyCode: displayed.currencyCode,
                             isPayer: isPayer, isPaid: isPayer || share.isPaid)
            }
            rows.append(Entry(expense: expense, category: categoryName(expense), payer: payerName,
                              receipt: expense.receiptDisplay(snapshot: snapshot), shares: shares))
        }
        entries = rows
        balances = net.map { id, amount in
            Balance(name: names[id] ?? localization.text("Traveler"), ledgerUSD: amount)
        }.sorted {
            if abs($0.ledgerUSD) != abs($1.ledgerUSD) { return abs($0.ledgerUSD) > abs($1.ledgerUSD) }
            return $0.name < $1.name
        }
    }

    var totalUSD: Double { entries.reduce(0) { $0 + $1.expense.totalAmount } }
    var unsettledCount: Int { entries.filter { !$0.isSettled }.count }

    func money(_ amount: Double, code: String) -> String {
        AppCurrencyFormatter.string(amount: amount, currencyCode: code,
                                    locale: localization.locale, minimumFractionDigits: 2)
    }

    func reportingMoney(_ ledgerUSD: Double) -> String {
        money(ledgerUSD * reportingRate, code: reportingCurrency)
    }

    /// PDF dates follow the app language and locale. CSV dates remain ISO
    /// 8601 and numeric cells keep a decimal point for portable import.
    func date(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = localization.locale
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = dateTimeZone
        formatter.dateStyle = .medium
        return formatter.string(from: date)
    }

    func isoDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = dateTimeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    var rateDescription: String {
        guard reportingCurrency != "USD" else { return localization.text("Reporting totals use the recorded USD ledger.") }
        let rate = AppCurrencyFormatter.numberText(amount: reportingRate, locale: localization.locale,
                                                    maximumFractionDigits: 8)
        let updated = reportingRateDate.map {
            " • " + localization.bundle.localizedString(forKey: "social.activity.fallback.updated", value: "Updated", table: nil) + " " + date($0)
        } ?? ""
        return localization.text("Reporting rate") + ": 1 USD = \(rate) \(reportingCurrency) • ExchangeRate-API\(updated)."
    }

    func shareStatus(_ share: Share) -> String {
        if share.isPayer { return localization.text("Paid (own share)") }
        return share.isPaid ? localization.app("paid", "Paid") : localization.app("not_paid", "Not paid")
    }

    func receiptStatus(_ entry: Entry) -> String { localization.text(entry.receiptStatus) }

    /// Known machine-generated provenance labels are translated on export;
    /// arbitrary saved provenance text, source names and dates are preserved.
    func rateSource(_ expense: TripPlannerExpense) -> String {
        guard let source = expense.ledgerExchangeRateSource else { return "" }
        if source == "Recovered from recorded USD value" || source.hasPrefix("Reconstructed from full-precision USD ledger") {
            return localization.text("Recovered from recorded USD value")
        }
        if source == "USD (no conversion)" || source == "USD ledger (no conversion)" {
            return localization.text("USD (no conversion)")
        }
        return source
    }

    private func shareDescription(_ entry: Entry) -> String {
        entry.shares.map { share in
            "\(share.name): \(money(share.amount, code: share.currencyCode)) (\(shareStatus(share)))"
        }.joined(separator: "; ")
    }

    /// RFC 4180-style CSV with a UTF-8 BOM for spreadsheet apps. One row per
    /// expense; numeric amounts remain numeric and the canonical USD totals
    /// retain their stored precision. Never interpret user-entered text as
    /// spreadsheet formulas, even with leading whitespace/control characters.
    func csvData() -> Data {
        let l = localization
        let header = [
            l.bundle.localizedString(forKey: "trip_planner.trip_name", value: "Trip", table: nil),
            l.text("Date"), l.app("expense_title", "Expense"), l.app("category", "Category"), l.app("paid_by", "Paid by"),
            l.text("Original amount"), l.text("Original currency"), l.text("Original amount status"),
            l.text("Actual charged amount"), l.text("Actual charged currency"),
            l.text("Ledger total (USD)"), l.text("Open shares (USD)"), l.text("Settlement status"), l.text("Split details"),
            l.text("Reporting amount"), l.text("Reporting currency"), l.text("Reporting rate (currency per USD)"),
            l.text("Reporting rate date"), l.text("Recorded expense rate (USD per unit)"), l.text("Recorded rate source")
        ]
        var lines = [header.map { Self.csvText($0) }.joined(separator: ",")]
        for item in entries {
            let expense = item.expense
            let row = [
                Self.csvText(tripTitle), Self.csvText(isoDate(expense.date)), Self.csvText(expense.title),
                Self.csvText(item.category), Self.csvText(item.payer),
                Self.csvNumber(item.receiptAmount), Self.csvText(item.receiptCurrency), Self.csvText(receiptStatus(item)),
                Self.csvNumber(expense.chargedAmount), Self.csvText(expense.chargedCurrencyCode ?? ""),
                Self.csvNumber(expense.totalAmount), Self.csvNumber(item.openUSD),
                Self.csvText(item.isSettled ? l.app("settled_up", "Settled") : l.text("Open")), Self.csvText(shareDescription(item)),
                Self.csvNumber(expense.totalAmount * reportingRate), Self.csvText(reportingCurrency),
                Self.csvNumber(reportingRate), Self.csvText(reportingRateDate.map { isoDate($0) } ?? ""),
                Self.csvNumber(expense.ledgerExchangeRate), Self.csvText(rateSource(expense))
            ]
            lines.append(row.joined(separator: ","))
        }
        return Data(("\u{FEFF}" + lines.joined(separator: "\r\n") + "\r\n").utf8)
    }

    private static func csvNumber(_ amount: Double?) -> String {
        guard let amount, amount.isFinite else { return "" }
        return String(amount)
    }

    private static func csvText(_ text: String) -> String {
        let ignored = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
            .union(.init(charactersIn: "\u{FEFF}\u{200B}\u{200C}\u{200D}\u{2060}\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}"))
        let first = text.unicodeScalars.first { !ignored.contains($0) }
        let formulaPrefix = first.map { "=+-@＝＋－＠".unicodeScalars.contains($0) } ?? false
        let startsWithTabOrNewline = text.unicodeScalars.first.map { CharacterSet.newlines.contains($0) || $0.value == 9 } ?? false
        let safe = formulaPrefix || startsWithTabOrNewline ? "'" + text : text
        return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    static func filenameStem(for tripTitle: String, localization: TripPlannerExportLocalization = .init()) -> String {
        let allowed = CharacterSet.alphanumerics.union(.init(charactersIn: " -_"))
        let safe = tripTitle.unicodeScalars.map { allowed.contains($0) ? String($0) : "-" }.joined()
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: "-_")))
        return (safe.isEmpty ? localization.bundle.localizedString(forKey: "trip_planner.trip_name", value: "Trip", table: nil) : String(safe.prefix(80))) + " - " + localization.app("title", "Expenses")
    }
}

#if canImport(UIKit)
import UIKit
import SwiftUI

/// Generates a paginated, selectable-text PDF rather than a screenshot of
/// the scrolling UI. TextKit wraps long names, emoji, and non-Latin scripts.
@MainActor
private final class TripPlannerExpensePDFWriter {
    private let page = CGRect(x: 0, y: 0, width: 612, height: 792)
    private let margin: CGFloat = 42
    private let ink = UIColor(red: 0.15, green: 0.18, blue: 0.16, alpha: 1)
    private let muted = UIColor(red: 0.32, green: 0.36, blue: 0.34, alpha: 1)
    private let accent = UIColor(red: 0.17, green: 0.36, blue: 0.30, alpha: 1)
    private var y: CGFloat = 0
    private var pageNumber = 0
    private var localization = TripPlannerExportLocalization()
    private var isRTL: Bool { localization.locale.language.characterDirection == .rightToLeft }
    private var context: UIGraphicsPDFRendererContext?
    private var contentWidth: CGFloat { page.width - margin * 2 }
    private var bottom: CGFloat { page.height - margin - 26 }

    func data(for report: TripPlannerExpenseExportReport) -> Data {
        localization = report.localization
        let l = localization
        let format = UIGraphicsPDFRendererFormat()
        format.documentInfo = [
            kCGPDFContextTitle as String: report.tripTitle + " - " + l.app("title", "Expenses"),
            kCGPDFContextCreator as String: "Travel Adventure Finder"
        ]
        let renderer = UIGraphicsPDFRenderer(bounds: page, format: format)
        return renderer.pdfData { ctx in
            context = ctx
            pageNumber = 0
            beginPage()
            paragraph(l.text("PDF report").uppercased(with: l.locale), size: 10, weight: .semibold, color: accent, after: 9)
            paragraph(report.tripTitle, size: 26, weight: .bold, after: 7)
            paragraph(l.app("title", "Expenses") + ": " + l.number(report.entries.count) + " • " + l.text("Exported") + " " + report.date(report.generatedAt), size: 11, color: muted, after: 20)

            paragraph(l.app("stats.total_logged", "Total logged"), size: 11, weight: .semibold, color: muted, after: 3)
            paragraph(report.reportingMoney(report.totalUSD), size: 25, weight: .bold, color: accent, after: 3)
            if report.reportingCurrency != "USD" {
                paragraph(l.text("Recorded ledger") + ": " + report.money(report.totalUSD, code: "USD"), size: 10, color: muted, after: 4)
            }
            paragraph(report.rateDescription, size: 9, color: muted, after: 7)
            paragraph(report.unsettledCount == 0 ? l.app("stats.everyone_settled", "Everyone is settled") : l.app("stats.unpaid_balances", "Unpaid balances remaining") + ": " + l.number(report.unsettledCount),
                      size: 11, weight: .semibold, after: 17)

            section(l.app("outstanding_balances", "Outstanding balances"))
            if report.balances.isEmpty {
                paragraph(l.text("No balances"), size: 11, color: muted, after: 5)
            } else {
                for balance in report.balances {
                    let status: String
                    if abs(balance.ledgerUSD) <= 0.009 {
                        status = l.app("settled_up", "Settled up")
                    } else {
                        status = (balance.ledgerUSD > 0 ? l.app("should_receive", "Should receive") : l.app("still_owes", "Still owes")) + ": " +
                            report.reportingMoney(abs(balance.ledgerUSD))
                    }
                    paragraph(isolatedName(balance.name) + " — " + status, size: 11, after: 5)
                }
            }
            paragraph(l.text("Net of unpaid shares only; no money is transferred by this report."), size: 9, color: muted, after: 14)

            section(l.app("logged_expenses", "Logged expenses"))
            if report.entries.isEmpty { paragraph(l.app("none_yet", "No expenses yet."), size: 11, color: muted) }
            for (index, entry) in report.entries.enumerated() {
                var paragraphs: [PDFParagraph] = []
                @MainActor func append(_ text: String, size: CGFloat, weight: UIFont.Weight = .regular,
                            color: UIColor? = nil, after: CGFloat = 0) {
                    paragraphs.append(layoutParagraph(text, size: size, weight: weight, color: color, after: after))
                }
                let expense = entry.expense
                append(l.number(index + 1) + ". " + isolatedName(expense.title), size: 14, weight: .semibold, after: 4)
                let primaryAmount: String
                if let amount = entry.receiptAmount {
                    primaryAmount = (entry.receipt.kind == .estimated ? "≈ " : "") + report.money(amount, code: entry.receiptCurrency)
                } else {
                    primaryAmount = report.money(expense.totalAmount, code: "USD")
                }
                append(primaryAmount, size: 15, weight: .bold, color: accent, after: 4)
                append("\(report.date(expense.date)) • \(isolatedName(entry.category)) • " + l.app("paid_by", "Paid by") + " " + isolatedName(entry.payer), size: 10, color: muted, after: 5)
                if entry.receiptStatus != "Recorded" {
                    append(report.receiptStatus(entry), size: 9, color: muted, after: 4)
                }
                if entry.receiptCurrency != "USD" || entry.receiptAmount == nil {
                    append(l.text("Recorded ledger") + ": " + report.money(expense.totalAmount, code: "USD"), size: 10, color: muted, after: 4)
                }
                if let charged = expense.chargedAmount, let code = expense.chargedCurrencyCode {
                    append(l.text("Actual charge") + ": " + report.money(charged, code: code), size: 10, color: muted, after: 4)
                }
                append(entry.isSettled ? l.app("settled_up", "Settled up") : l.app("stats.unpaid_balances", "Unpaid balances remaining"), size: 10, weight: .semibold, after: 4)
                for share in entry.shares {
                    append(isolatedName(share.name) + " — " + report.money(share.amount, code: share.currencyCode) + " • " + report.shareStatus(share),
                              size: 10, after: 3)
                }
                // An ordinary expense and all of its shares should stay on
                // the same page. A very long entry can still flow across pages.
                let blockHeight = paragraphs.reduce(17) { $0 + $1.height }
                if blockHeight <= bottom - (margin + 6) {
                    ensureSpace(blockHeight)
                } else {
                    ensureSpace(76)
                }
                paragraphs.forEach(draw)
                divider()
            }
            if report.entries.contains(where: { $0.receiptStatus == "Reconstructed" }) {
                paragraph(l.text("Reconstructed original amounts were inferred from saved ledger conversions, not independently verified against receipts."),
                          size: 9, color: muted)
            }
            context = nil
        }
    }

    private func beginPage() {
        guard let context else { return }
        context.beginPage()
        pageNumber += 1
        UIColor.white.setFill()
        context.cgContext.fill(page)
        ("Travel Adventure Finder" as NSString).draw(at: CGPoint(x: margin, y: 22), withAttributes: [
            .font: UIFont.systemFont(ofSize: 9, weight: .semibold), .foregroundColor: muted
        ])
        let footer = (localization.text("Page") + " " + localization.number(pageNumber)) as NSString
        let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 9), .foregroundColor: muted]
        let width = footer.size(withAttributes: attributes).width
        footer.draw(at: CGPoint(x: page.width - margin - width, y: page.height - 30), withAttributes: attributes)
        y = margin + 6
    }

    private func ensureSpace(_ height: CGFloat) {
        if y + height > bottom { beginPage() }
    }

    private func section(_ title: String) {
        ensureSpace(45)
        paragraph(title, size: 16, weight: .bold, after: 10)
    }

    private func divider() {
        ensureSpace(17)
        y += 5
        context?.cgContext.setStrokeColor(UIColor(white: 0.87, alpha: 1).cgColor)
        context?.cgContext.setLineWidth(0.6)
        context?.cgContext.move(to: CGPoint(x: margin, y: y))
        context?.cgContext.addLine(to: CGPoint(x: page.width - margin, y: y))
        context?.cgContext.strokePath()
        y += 12
    }

    /// Keep the report's label/amount order left-to-right while preserving
    /// the natural shaping and direction of names in any language.
    private func isolatedName(_ name: String) -> String {
        "\u{2068}" + name + "\u{2069}"
    }

    private struct PDFParagraph {
        let storage: NSTextStorage
        let manager: NSLayoutManager
        let fragments: [(rect: CGRect, glyphs: NSRange, height: CGFloat)]
        let after: CGFloat

        var height: CGFloat {
            fragments.reduce(after) { $0 + $1.height }
        }
    }

    private func layoutParagraph(_ text: String, size: CGFloat, weight: UIFont.Weight = .regular,
                                 color: UIColor? = nil, after: CGFloat = 0) -> PDFParagraph {
        let style = NSMutableParagraphStyle()
        style.alignment = isRTL ? .right : .left
        style.baseWritingDirection = isRTL ? .rightToLeft : .leftToRight
        style.lineBreakMode = .byWordWrapping
        let storage = NSTextStorage(string: text, attributes: [
            .font: UIFont.systemFont(ofSize: size, weight: weight),
            .foregroundColor: color ?? ink,
            .paragraphStyle: style
        ])
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: contentWidth, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        let glyphs = manager.glyphRange(for: container)
        var fragments: [(rect: CGRect, glyphs: NSRange, height: CGFloat)] = []
        manager.enumerateLineFragments(forGlyphRange: glyphs) { rect, _, _, glyphRange, _ in
            fragments.append((rect, glyphRange, max(rect.height, size + 2)))
        }
        return PDFParagraph(storage: storage, manager: manager, fragments: fragments, after: text.isEmpty ? 0 : after)
    }

    private func draw(_ layout: PDFParagraph) {
        // Retain the TextKit storage while drawing its shaped glyphs.
        withExtendedLifetime(layout.storage) {
            for fragment in layout.fragments {
                ensureSpace(fragment.height)
                let origin = CGPoint(x: margin, y: y - fragment.rect.minY)
                layout.manager.drawGlyphs(forGlyphRange: fragment.glyphs, at: origin)
                y += fragment.height
            }
            y += layout.after
        }
    }

    private func paragraph(_ text: String, size: CGFloat, weight: UIFont.Weight = .regular,
                           color: UIColor? = nil, after: CGFloat = 0) {
        draw(layoutParagraph(text, size: size, weight: weight, color: color, after: after))
    }

}

enum TripPlannerExpenseExportFormat: String {
    case pdf, csv
}

/// The user chooses the destination in the system share sheet. Artifacts are
/// written to a unique temporary directory, never to the trip or the server.
struct TripPlannerExpenseExportFile: Identifiable {
    let id = UUID()
    let url: URL
    let directory: URL

    @MainActor
    static func make(report: TripPlannerExpenseExportReport, format: TripPlannerExpenseExportFormat) throws -> Self {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TripExpenseExport-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(TripPlannerExpenseExportReport.filenameStem(for: report.tripTitle, localization: report.localization))
            .appendingPathExtension(format.rawValue)
        do {
            let data = format == .pdf ? TripPlannerExpensePDFWriter().data(for: report) : report.csvData()
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return Self(url: url, directory: directory)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }
}

struct TripPlannerExpenseShareSheet: UIViewControllerRepresentable {
    let file: TripPlannerExpenseExportFile

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [file.url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) { }
}
#endif
