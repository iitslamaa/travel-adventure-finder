//
//  SectionCard.swift
//  TravelScoreriOS
//
//  Created by Lama Yassine on 2/14/26.
//

import Foundation
import SwiftUI
struct SectionCard<Content: View>: View {
    let title: String?
    let content: Content

    init(title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(Theme.ink)
            }

            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Theme.controlPaper)
        .clipShape(RoundedRectangle(cornerRadius: 24))
        .overlay(
            RoundedRectangle(cornerRadius: 24)
                .stroke(Color.black.opacity(0.06), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.08), radius: 8, y: 4)
    }
}

// Shared chrome for profile choice sheets. Keep the native scrolling/list
// behavior, but use the same paper, ink, and selected-state accent as Settings.
struct ProfileSelectionSheet<Content: View>: View {
    let title: String
    var subtitle: String? = nil
    var searchText: Binding<String>? = nil
    let onCancel: () -> Void
    var onSave: (() -> Void)? = nil
    var canSave = true
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button(action: onCancel) {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .background(.white.opacity(0.75), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("common.cancel"))

                Text(title)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .accessibilityAddTraits(.isHeader)

                if let onSave {
                    Button(action: onSave) {
                        Text("common.save")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(canSave ? .white : Theme.ink.opacity(0.55))
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                            .background(canSave ? Theme.accent : Color.white.opacity(0.65), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSave)
                } else {
                    Color.clear.frame(width: 44, height: 44).accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 8)

            if let subtitle {
                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(Theme.ink.opacity(0.75))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 12)
            }

            if let searchText {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(Theme.ink.opacity(0.65))
                    TextField("profile.settings.search_countries", text: searchText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .tint(Theme.ink)
                    if !searchText.wrappedValue.isEmpty {
                        Button { searchText.wrappedValue = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(Theme.ink.opacity(0.65))
                                .frame(width: 44, height: 44)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("common.clear"))
                    }
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 48)
                .background(.white.opacity(0.85), in: RoundedRectangle(cornerRadius: 14))
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }

            List {
                content
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .tint(Theme.accent)
        }
        .foregroundStyle(Theme.ink)
        .background {
            Theme.pageBackground("travel4")
                .overlay(Theme.controlPaper.opacity(0.91))
                .ignoresSafeArea()
        }
        .presentationDragIndicator(.visible)
    }
}

struct ProfileSelectionRow: View {
    let title: String
    var leading: String? = nil
    var subtitle: String? = nil
    var isSelected = false
    var action: (() -> Void)? = nil

    var body: some View {
        Group {
            if let action {
                Button(action: action) { row }
                    .buttonStyle(.plain)
            } else {
                row
            }
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .listRowBackground(Theme.controlPaper)
        .listRowSeparatorTint(Theme.ink.opacity(0.12))
    }

    private var row: some View {
        HStack(spacing: 12) {
            if let leading {
                Text(leading)
                    .font(.title3)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(Theme.ink)
                if let subtitle {
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(Theme.ink.opacity(0.7))
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if isSelected {
                Image(systemName: "checkmark.circle.fill")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: 40)
        .contentShape(Rectangle())
    }
}
