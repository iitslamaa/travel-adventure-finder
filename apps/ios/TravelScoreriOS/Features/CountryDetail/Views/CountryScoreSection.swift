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

// Only the prose itself can collapse. All original card headings, score pills,
// source links and other detail rows remain in their original places.
private struct CountryDetailDescriptionHeights: Equatable {
    var preview: CGFloat = 0
    var full: CGFloat = 0
}

private struct CountryDetailDescriptionHeightsKey: PreferenceKey {
    static let defaultValue = CountryDetailDescriptionHeights()
    static func reduce(value: inout CountryDetailDescriptionHeights, nextValue: () -> CountryDetailDescriptionHeights) {
        let next = nextValue()
        value.preview = max(value.preview, next.preview)
        value.full = max(value.full, next.full)
    }
}

struct CountryDetailLongDescription: View {
    let text: String
    let title: String
    var countryName: String? = nil
    var fullSourceDescription: String? = nil
    var sourceURL: URL? = nil
    var sourceLabel: String? = nil
    var lines: Int = 5
    @State private var overflows = false
    @State private var showsFullDescription = false

    // Advisory source text was not previously shown inline. Expose lengthy
    // source material in the drawer without adding another paragraph to the card.
    private var hasLongSource: Bool {
        guard let fullSourceDescription else { return false }
        return fullSourceDescription != text && fullSourceDescription.count > 200
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(text)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(lines)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    GeometryReader { proxy in
                        Color.clear.preference(key: CountryDetailDescriptionHeightsKey.self,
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
                                Color.clear.preference(key: CountryDetailDescriptionHeightsKey.self,
                                                       value: .init(full: proxy.size.height))
                            }
                        }
                }
                .onPreferenceChange(CountryDetailDescriptionHeightsKey.self) { heights in
                    guard heights.preview > 0, heights.full > 0 else { return }
                    let next = heights.full > heights.preview + 1
                    if overflows != next { overflows = next }
                }

            if overflows || hasLongSource {
                Button { showsFullDescription = true } label: {
                    Text("common.show_more")
                        .font(.footnote)
                        .fontWeight(.semibold)
                }
                .accessibilityLabel(Text("common.show_more") + Text(verbatim: ": \(title)"))
            }
        }
        .sheet(isPresented: $showsFullDescription) {
            CountryDetailDetailsSheet(title: title) {
                if let countryName {
                    Text(countryName).font(.headline)
                }
                Text(text)
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                if let fullSourceDescription, fullSourceDescription != text {
                    Divider()
                    Text(fullSourceDescription)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let sourceURL, let sourceLabel {
                    Link(sourceLabel, destination: sourceURL).font(.footnote)
                }
            }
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
