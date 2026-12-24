//
//  BucketToggleButton.swift
//  TravelScoreriOS
//

import SwiftUI

/// A single, accessible membership control everywhere a country is presented.
/// Independent bookmark and visited states intentionally support return trips.
struct CountryMembershipButton: View {
    @EnvironmentObject private var session: SessionManager
    @EnvironmentObject private var profile: ProfileViewModel
    @EnvironmentObject private var bucket: BucketListStore
    @EnvironmentObject private var traveled: TraveledStore

    let country: Country
    let kind: PlanningListKind
    var labeled = false

    @State private var pendingSelection: Bool?
    @State private var showError = false

    private var selected: Bool {
        (kind == .bucket ? bucket.ids : traveled.ids).contains(country.id)
    }

    private var displayedSelection: Bool { pendingSelection ?? selected }
    private var title: String {
        kind == .bucket ? kind.title : kind.shortTitle
    }

    private var actionLabel: String {
        String(format: String(localized: displayedSelection
               ? "planning.country_toggle.remove_format"
               : "planning.country_toggle.add_format"), locale: AppDisplayLocale.current, title)
    }

    var body: some View {
        Button {
            guard pendingSelection == nil, !profile.isSavingCountryMembership else { return }
            let requested = !selected
            pendingSelection = requested
            Task { @MainActor in
                let success = await profile.setCountryMembership(
                    country.id, kind: kind, isSelected: requested,
                    session: session, bucket: bucket, traveled: traveled
                )
                pendingSelection = nil
                showError = !success
            }
        } label: {
            HStack(spacing: 7) {
                if pendingSelection != nil {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 20, height: 22)
                } else {
                    Image(systemName: displayedSelection ? kind.filledIcon : kind.icon)
                        .font(.system(size: 18, weight: .semibold))
                        .frame(width: 20, height: 22)
                }

                if labeled {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .foregroundStyle(displayedSelection ? kind.membershipInk : Theme.ink)
            .padding(.horizontal, labeled ? 12 : 0)
            .frame(minWidth: 44, maxWidth: labeled ? .infinity : 44, minHeight: 44)
            .background {
                RoundedRectangle(cornerRadius: labeled ? 14 : 13, style: .continuous)
                    .fill(displayedSelection ? kind.membershipPaper : Theme.controlPaper)
                    .overlay {
                        RoundedRectangle(cornerRadius: labeled ? 14 : 13, style: .continuous)
                            .strokeBorder(displayedSelection ? kind.membershipInk.opacity(0.30) : Theme.ink.opacity(0.12), lineWidth: 1)
                    }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(profile.isSavingCountryMembership || pendingSelection != nil)
        .accessibilityLabel(actionLabel + ", " + country.localizedDisplayName)
        .accessibilityAddTraits(displayedSelection ? .isSelected : [])
        .accessibilityRemoveTraits(displayedSelection ? [] : .isSelected)
        .accessibilityIdentifier("country.membership.\(country.id).\(kind == .bucket ? "bucket" : "visited")")
        .alert("common.error", isPresented: $showError) {
            Button("common.done", role: .cancel) {}
        } message: {
            Text("feedback.error")
        }
    }
}

struct CountryMembershipActions: View {
    let country: Country

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                CountryMembershipButton(country: country, kind: .bucket, labeled: true)
                CountryMembershipButton(country: country, kind: .visited, labeled: true)
            }
            VStack(spacing: 8) {
                CountryMembershipButton(country: country, kind: .bucket, labeled: true)
                CountryMembershipButton(country: country, kind: .visited, labeled: true)
            }
        }
    }
}

struct SavedCountryListHeader: View {
    let kind: PlanningListKind
    let count: Int
    let onAdd: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Label(AppNumberFormatting.integerString(count), systemImage: kind.filledIcon)
                .font(.title3.weight(.semibold))
                .foregroundStyle(kind.membershipInk)
                .accessibilityLabel(kind.title + ", " + AppNumberFormatting.integerString(count))

            Spacer(minLength: 8)

            Button(action: onAdd) {
                Label("common.add", systemImage: "plus")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .background(Capsule().fill(Theme.ink))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(kind.pickerTitle)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Theme.listCardBackground(corner: 20))
        .padding(.horizontal, Theme.pageHorizontalInset)
        .padding(.top, 6)
    }
}

struct SavedCountrySearchField: View {
    @Binding var text: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Theme.ink.opacity(0.78))
            TextField("", text: $text, prompt: Text("discovery.country_list.search_placeholder").foregroundStyle(Theme.ink.opacity(0.58)))
                .foregroundStyle(Theme.ink)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Theme.ink)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("common.clear"))
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 48)
        .background(RoundedRectangle(cornerRadius: 15).fill(Theme.controlPaper))
    }
}
