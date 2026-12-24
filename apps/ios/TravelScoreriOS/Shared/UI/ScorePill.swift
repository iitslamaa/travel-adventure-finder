//
//  ScorePill.swift
//  TravelScoreriOS
//

import SwiftUI

struct ScorePill: View {
    enum Band {
        case good      // green
        case warn      // yellow
        case bad       // orange
        case danger    // red
    }

    let score: Double
    let band: Band?
    let compact: Bool

    // Default initializer (normal score-based coloring)
    init(score: Int, compact: Bool = false) {
        self.score = Double(score)
        self.band = nil
        self.compact = compact
    }

    init(score: Double, compact: Bool = false) {
        self.score = score
        self.band = nil
        self.compact = compact
    }

    // Explicit band initializer (used for affordability or any backend-driven band)
    init(score: Int, band: Band?, compact: Bool = false) {
        self.score = Double(score)
        self.band = band
        self.compact = compact
    }

    init(score: Double, band: Band?, compact: Bool = false) {
        self.score = score
        self.band = band
        self.compact = compact
    }

    var body: some View {
        Text(formattedScore)
            .font((compact ? Font.caption : Font.subheadline).weight(.bold))
            .monospacedDigit()
            .padding(.horizontal, compact ? 9 : 14)
            .padding(.vertical, compact ? 3 : 8)
            .foregroundStyle(scoreInk)
            .background(
                Capsule()
                    .fill(resolvedColor.opacity(0.10))
            )
            .overlay(
                Capsule()
                    .stroke(resolvedColor.opacity(0.45), lineWidth: 1.5)
            )
            .accessibilityLabel(String(format: String(localized: "common.score_accessibility_format"), Int(score)))
    }

    private var formattedScore: String {
        AppNumberFormatting.integerString(score)
    }

    // Keep the original score-colored outline and tint, but use darker
    // semantic ink so the number remains readable against the paper.
    private var scoreInk: Color {
        let resolvedBand: Band
        if let band {
            resolvedBand = band
        } else {
            switch Int(score) {
            case 80...100: resolvedBand = .good
            case 60..<80: resolvedBand = .warn
            case 40..<60: resolvedBand = .bad
            default: resolvedBand = .danger
            }
        }
        switch resolvedBand {
        case .good: return Color(red: 0.08, green: 0.39, blue: 0.19)
        case .warn: return Color(red: 0.47, green: 0.35, blue: 0.03)
        case .bad: return Color(red: 0.57, green: 0.28, blue: 0.03)
        case .danger: return Color(red: 0.62, green: 0.13, blue: 0.12)
        }
    }

    /// Unified color resolver:
    /// - If a backend-driven band exists → use it
    /// - Otherwise fall back to canonical score buckets
    private var resolvedColor: Color {
        if let band {
            switch band {
            case .good:
                return ScoreColor.background(for: 100)
            case .warn:
                return ScoreColor.background(for: 70)
            case .bad:
                return ScoreColor.background(for: 50)
            case .danger:
                return ScoreColor.background(for: 10)
            }
        }

        return ScoreColor.background(for: Int(score))
    }
}
