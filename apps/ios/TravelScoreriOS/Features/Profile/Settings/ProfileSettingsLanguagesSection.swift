//
//  ProfileSettingsLanguagesSection.swift
//  TravelScoreriOS
//

import SwiftUI

struct ProfileSettingsLanguagesSection: View {
    @Binding var languages: [LanguageEntry]
    @Binding var showAddLanguage: Bool
    @State private var editingLanguage: LanguageEntry?

    private func displayName(for entry: LanguageEntry) -> String {
        LanguageRepository.shared.localizedDisplayName(for: entry.canonicalCode)
    }

    var body: some View {
        SectionCard(title: String(localized: "profile.settings.languages.title")) {
            VStack(spacing: 0) {
                if languages.isEmpty {
                    Text("profile.settings.languages.empty")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 8)
                }
                ForEach(languages) { entry in
                    Button {
                        editingLanguage = entry
                    } label: {
                        HStack(spacing: 10) {
                            Text(displayName(for: entry))
                                .font(.body.weight(.medium))
                                .foregroundStyle(Theme.ink)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                            Text(entry.normalizedProficiency.label)
                                .font(.subheadline)
                                .foregroundStyle(Theme.ink.opacity(0.72))
                                .multilineTextAlignment(.trailing)
                                .fixedSize(horizontal: false, vertical: true)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Theme.ink.opacity(0.45))
                        }
                        .padding(.vertical, 8)
                        .frame(minHeight: 48)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)

                    Divider().opacity(0.25)
                }
                Button {
                    showAddLanguage = true
                } label: {
                    Label("profile.settings.languages.add", systemImage: "plus")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .sheet(item: $editingLanguage) { entry in
            ProfileSelectionSheet(
                title: displayName(for: entry),
                subtitle: String(localized: "profile.settings.languages.proficiency"),
                onCancel: { editingLanguage = nil }
            ) {
                ForEach(LanguageProficiency.allCases) { proficiency in
                    ProfileSelectionRow(title: proficiency.label, isSelected: entry.normalizedProficiency == proficiency) {
                        if let index = languages.firstIndex(where: { $0.id == entry.id }) {
                            languages[index].proficiency = proficiency.storageValue
                        }
                        editingLanguage = nil
                    }
                }
                Section {
                    Button(role: .destructive) {
                        languages.removeAll { $0.id == entry.id }
                        editingLanguage = nil
                    } label: {
                        Label(String(localized: "common.delete"), systemImage: "trash")
                            .frame(minHeight: 40)
                    }
                    .tint(.red)
                    .listRowBackground(Theme.controlPaper)
                }
            }
            .presentationDetents([.medium, .large])
        }
    }
}
