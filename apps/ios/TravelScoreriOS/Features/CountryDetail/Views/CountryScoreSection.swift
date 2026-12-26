//
//  CountryScoreSection.swift
//  TravelScoreriOS
//
//  Created by Lama Yassine on 2/23/26.
//

import Foundation
import SwiftUI

/// Reusable score section layout used ONLY inside CountryDetailView.
/// Keeps CountryDetail consistent and future-proof.
struct CountryScoreSection: View {

    let title: String
    let weight: Int
    let score: Int
    let headline: String
    let subtitle: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {

            // Title row
            HStack {
                Text(title)
                    .font(.headline)

                Spacer()

                Text("\(AppNumberFormatting.integerString(weight))%")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            // Score + description row
            HStack(alignment: .top, spacing: 12) {

                // CountryDetail-specific pill styling (independent from ScorePill)
                Text(AppNumberFormatting.integerString(score))
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(
                        Capsule()
                            .fill(backgroundColor(for: score))
                    )
                    .overlay(
                        Capsule()
                            .stroke(
                                borderColor(for: score),
                                lineWidth: 1
                            )
                    )

                VStack(alignment: .leading, spacing: 6) {

                    Text(headline)
                        .font(.subheadline)
                        .fontWeight(.semibold)
                        .fixedSize(horizontal: false, vertical: true)

                    if let subtitle {
                        Text(subtitle)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer()
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.thinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func backgroundColor(for score: Int) -> Color {
        switch score {
        case 80...100: return Color.green.opacity(0.15)
        case 60..<80: return Color.yellow.opacity(0.15)
        case 40..<60: return Color.orange.opacity(0.15)
        default: return Color.red.opacity(0.15)
        }
    }

    private func borderColor(for score: Int) -> Color {
        switch score {
        case 80...100: return .green
        case 60..<80: return .yellow
        case 40..<60: return .orange
        default: return .red
        }
    }
}

// Shared layout for the country-detail summaries. Keep the existing scrapbook
// surface and score styling; only the hierarchy and disclosure change.
struct CountryDetailCardHeading: View {
    let title: String
    let score: Int?

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(title)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Text(score.map { AppNumberFormatting.integerString($0) } ?? String(localized: "common.em_dash"))
                .font(.system(size: 22, weight: .bold, design: .rounded))
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Capsule().fill(CountryScoreStyling.backgroundColor(for: score)))
                .overlay(Capsule().stroke(CountryScoreStyling.borderColor(for: score), lineWidth: 1))
                .fixedSize()
        }
        .accessibilityElement(children: .combine)
    }
}

extension View {
    // Match the original inner card exactly. The enclosing scrapbookSection
    // remains responsible for the original outer paper layer and shadow.
    func countryDetailSummarySurface() -> some View {
        padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.countryDetailCardBackground(corner: 14))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

// Compare the rendered line-limited height against the natural height at the
// same width, rather than guessing from character counts (which fail in other
// languages, with Dynamic Type, and on smaller screens).
private struct CountryDetailTextHeights: Equatable {
    var preview: CGFloat = 0
    var full: CGFloat = 0
}

private struct CountryDetailTextHeightsKey: PreferenceKey {
    static let defaultValue = CountryDetailTextHeights()
    static func reduce(value: inout CountryDetailTextHeights, nextValue: () -> CountryDetailTextHeights) {
        let next = nextValue()
        value.preview = max(value.preview, next.preview)
        value.full = max(value.full, next.full)
    }
}

struct CountryDetailTextPreview: View {
    let text: String
    var lines: Int = 3
    @Binding var overflows: Bool

    var body: some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .lineLimit(lines)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(key: CountryDetailTextHeightsKey.self,
                                           value: .init(preview: proxy.size.height))
                }
            }
            .background(alignment: .topLeading) {
                Text(text)
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .hidden()
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
                    .background {
                        GeometryReader { proxy in
                            Color.clear.preference(key: CountryDetailTextHeightsKey.self,
                                                   value: .init(full: proxy.size.height))
                        }
                    }
            }
            .onPreferenceChange(CountryDetailTextHeightsKey.self) { heights in
                guard heights.preview > 0, heights.full > 0 else { return }
                let next = heights.full > heights.preview + 1
                if overflows != next { overflows = next }
            }
    }
}

struct CountryDetailMoreButton: View {
    let accessibilityTitle: String
    let action: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Divider().opacity(0.65)
            Button(action: action) {
                HStack {
                    Text("common.show_more")
                        .font(.footnote.weight(.semibold))
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .accessibilityHidden(true)
                }
                .foregroundStyle(Theme.ink)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("common.show_more") + Text(verbatim: ": \(accessibilityTitle)"))
        }
    }
}

struct CountryDetailDetailsSheet<Content: View>: View {
    let title: String
    let content: () -> Content
    @Environment(\.dismiss) private var dismiss

    init(title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                Text(title)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(Theme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                        .frame(width: 44, height: 44)
                        .background(Theme.chromeIconButtonBackground(size: 44))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("common.close"))
            }
            .padding(.horizontal, 20)
            .padding(.top, 24)
            .padding(.bottom, 12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    content()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            .scrollIndicators(.visible)
        }
        .background(Theme.controlPaper.ignoresSafeArea())
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Theme.controlPaper)
    }
}
