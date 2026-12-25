import SwiftUI
import PhotosUI
import UIKit

struct ProfileSettingsView: View {
    private static let passportSelectionExcludedCodes: Set<String> = ["AQ", "BV", "HM"]

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var profileVM: ProfileViewModel
    @EnvironmentObject private var sessionManager: SessionManager
    @EnvironmentObject private var currencyPreferenceStore: CurrencyPreferenceStore

    private let viewedUserId: UUID

    init(profileVM: ProfileViewModel, viewedUserId: UUID) {
        self.profileVM = profileVM
        self.viewedUserId = viewedUserId
    }

    // MARK: - Draft state (UI only)

    @State private var firstName: String = ""
    @State private var lastName: String = ""
    @State private var username: String = ""

    @State private var homeCountries: Set<String> = []
    @State private var nextDestination: String? = nil
    @State private var currentCountry: String? = nil
    @State private var favoriteCountries: [String] = []

    @State private var travelMode: TravelMode? = nil
    @State private var travelStyle: TravelStyle? = nil
    @State private var defaultCurrencyCode: String = CurrencyPreferenceStore.persistedDefaultCurrencyCode()
    @State private var passportNationalities: Set<String> = []
    @State private var visaPassportCountryCode: String? = nil

    @State private var languages: [LanguageEntry] = []

    @State private var hasLoadedProfile = false

    // Avatar picker state
    @State private var selectedPhotoItem: PhotosPickerItem? = nil
    @State private var selectedUIImage: UIImage? = nil
    @State private var isUploadingAvatar = false
    @State private var shouldRemoveAvatar = false

    // Sheets / dialogs

    private enum ActiveSheet: Identifiable, Hashable {
        case home
        case currentCountry
        case favoriteCountries
        case nextDestination
        case addLanguage
        case editLanguage(UUID)
        case travelMode
        case travelStyle
        case defaultCurrency
        case passportNationalities

        var id: Self { self }
    }

    @State private var activeSheet: ActiveSheet?
    @State private var currencySearch = ""

    // Delete account state
    @State private var showDeleteConfirm = false
    @State private var showDeleteSheet = false
    @State private var deleteText = ""
    @State private var isDeleting = false
    @State private var deleteError: String? = nil
    @State private var showSaveSuccess = false
    @State private var isSavingProfile = false
    @State private var usernameError: String? = nil
    @State private var saveErrorMessage: String? = nil
    @State private var isLoggingOut = false
    private var isFormValid: Bool {
        let trimmedName = firstName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUsername = username.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmedName.isEmpty && !trimmedUsername.isEmpty
    }

    private var hasChanges: Bool {
        guard hasLoadedProfile else { return false }
        guard let profile = profileVM.profile else { return false }

        let originalFirstName = profile.firstName ?? ""
        let originalLastName = profile.lastName ?? ""
        let originalUsername = profile.username
        let originalHomeCountries = Set(profile.livedCountries)
        let originalTravelMode = profile.travelMode.first.flatMap { TravelMode(rawValue: $0) }
        let originalTravelStyle = profile.travelStyle.first.flatMap { TravelStyle(rawValue: $0) }
        let originalDefaultCurrencyCode = AppCurrencyCatalog.normalizedCode(profile.defaultCurrencyCode)
            ?? CurrencyPreferenceStore.persistedDefaultCurrencyCode()
        let originalNextDestination = profile.nextDestination
        let originalCurrentCountry = profile.currentCountry
        let originalFavoriteCountries = profile.favoriteCountries ?? []
        let originalPassportNationalities = Set(profileVM.passportNationalities)
        let originalVisaPassportCountryCode = profileVM.visaPassportCountryCode
        let originalLanguages = profile.languages.map { ($0.code, $0.proficiency) }
        let currentLanguages = languages.map { ($0.name, $0.proficiency) }

        let avatarChanged = shouldRemoveAvatar || selectedUIImage != nil

        return firstName != originalFirstName
            || lastName != originalLastName
            || username != originalUsername
            || homeCountries != originalHomeCountries
            || travelMode != originalTravelMode
            || travelStyle != originalTravelStyle
            || defaultCurrencyCode != originalDefaultCurrencyCode
            || nextDestination != originalNextDestination
            || currentCountry != originalCurrentCountry
            || favoriteCountries.sorted() != originalFavoriteCountries.sorted()
            || passportNationalities != originalPassportNationalities
            || visaPassportCountryCode != originalVisaPassportCountryCode
            || !currentLanguages.elementsEqual(originalLanguages, by: { $0 == $1 })
            || avatarChanged
    }

    private struct DraftRefreshSignature: Equatable {
        let text: [String]
        let countries: Set<String>
        let nationalities: Set<String>
        let favorites: [String]
        let languages: [[String]]
        let image: ObjectIdentifier?
        let removeAvatar: Bool
    }

    private var draftRefreshSignature: DraftRefreshSignature {
        DraftRefreshSignature(
            text: [firstName, lastName, username, String(describing: nextDestination),
                   String(describing: currentCountry), String(describing: travelMode),
                   String(describing: travelStyle), defaultCurrencyCode,
                   String(describing: visaPassportCountryCode)],
            countries: homeCountries, nationalities: passportNationalities,
            favorites: favoriteCountries, languages: languages.map { [$0.name, $0.proficiency] },
            image: selectedUIImage.map { ObjectIdentifier($0) }, removeAvatar: shouldRemoveAvatar
        )
    }

    private func seedProfileDraft() {
        hasLoadedProfile = true
        if let profile = profileVM.profile {
            firstName = profile.firstName ?? profile.tripDisplayName
            lastName = profile.lastName ?? ""
            username = profile.username

            homeCountries = Set(profile.livedCountries)
            travelMode = profile.travelMode.first.flatMap { TravelMode(rawValue: $0) }
            travelStyle = profile.travelStyle.first.flatMap { TravelStyle(rawValue: $0) }
            defaultCurrencyCode = AppCurrencyCatalog.normalizedCode(profile.defaultCurrencyCode)
                ?? currencyPreferenceStore.defaultCurrencyCode
            nextDestination = profile.nextDestination
            passportNationalities = Set(profileVM.passportNationalities)
            visaPassportCountryCode = profileVM.visaPassportCountryCode ?? profileVM.passportNationalities.sorted().first

            currentCountry = profile.currentCountry
            favoriteCountries = profile.favoriteCountries ?? []

            languages = profile.languages.map {
                LanguageEntry(
                    name: $0.code,
                    proficiency: LanguageProficiency(storageValue: $0.proficiency).storageValue
                )
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            settingsHeader
            Group {

                // Wait for profile to exist before rendering settings UI
                if profileVM.profile == nil {
                    VStack {
                        ProgressView()
                            .padding(.top, 40)
                        Text("profile.settings.loading_profile")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                else if SupabaseManager.shared.currentUserId != viewedUserId {
                    Color.clear
                        .onAppear {
                            dismiss()
                        }
                }

                else {
                    settingsContent()
                        .onAppear {
                            if !hasLoadedProfile { seedProfileDraft() }
                        }
                        .pageRefresh(scope: viewedUserId.uuidString) {
                            guard hasLoadedProfile, !hasChanges, activeSheet == nil,
                                  !isSavingProfile, !isUploadingAvatar else { return }
                            let before = draftRefreshSignature
                            await profileVM.reloadProfile()
                            // The user may have started typing while the network
                            // request was running. Do not replace those inputs.
                            guard before == draftRefreshSignature, activeSheet == nil,
                                  !isSavingProfile, !isUploadingAvatar,
                                  SupabaseManager.shared.currentUserId == viewedUserId else { return }
                            seedProfileDraft()
                        }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
        }
        .background(Theme.pageBackground("travel4").ignoresSafeArea())
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .sheet(item: $activeSheet) { sheet in
            switch sheet {

            case .home:
                CountryMultiSelectView(
                    title: String(localized: "profile.settings.sheet.home_countries_title"),
                    subtitle: String(localized: "profile.settings.sheet.home_countries_subtitle"),
                    selection: $homeCountries
                )

            case .currentCountry:
                CountrySingleSelectView(
                    title: String(localized: "profile.settings.sheet.select_current_country"),
                    selection: $currentCountry
                )

            case .favoriteCountries:
                CountryMultiSelectView(
                    title: String(localized: "profile.settings.sheet.favorite_countries_title"),
                    subtitle: String(localized: "profile.settings.sheet.favorite_countries_subtitle"),
                    selection: Binding(
                        get: { Set(favoriteCountries) },
                        set: { favoriteCountries = Array($0) }
                    )
                )

            case .nextDestination:
                CountrySingleSelectView(
                    title: String(localized: "profile.settings.sheet.select_next_destination"),
                    selection: $nextDestination,
                    excludedCodes: RestrictedTerritoryCatalog.ids
                )

            case .addLanguage:
                AddLanguageView(selectedLanguages: languages) { entry in
                    if !languages.contains(where: { $0.name == entry.name }) {
                        languages.append(entry)
                    }
                }

            case .editLanguage(let id):
                if let entry = languages.first(where: { $0.id == id }) {
                    ProfileSelectionSheet(
                        title: LanguageRepository.shared.localizedDisplayName(for: entry.canonicalCode),
                        subtitle: String(localized: "profile.settings.languages.proficiency"),
                        onCancel: { activeSheet = nil }
                    ) {
                        ForEach(LanguageProficiency.allCases) { proficiency in
                            ProfileSelectionRow(title: proficiency.label, isSelected: entry.normalizedProficiency == proficiency) {
                                if let index = languages.firstIndex(where: { $0.id == id }) {
                                    languages[index].proficiency = proficiency.storageValue
                                }
                                activeSheet = nil
                            }
                        }
                        Section {
                            Button(role: .destructive) {
                                languages.removeAll { $0.id == id }
                                activeSheet = nil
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

            case .travelMode:
                ProfileSelectionSheet(
                    title: String(localized: "profile.settings.travel.mode"),
                    onCancel: { activeSheet = nil }
                ) {
                    ForEach(TravelMode.allCases) { mode in
                        ProfileSelectionRow(title: mode.label, isSelected: travelMode == mode) {
                            travelMode = mode
                            activeSheet = nil
                        }
                    }
                }
                .presentationDetents([.medium, .large])

            case .travelStyle:
                ProfileSelectionSheet(
                    title: String(localized: "profile.settings.travel.style"),
                    onCancel: { activeSheet = nil }
                ) {
                    ForEach(TravelStyle.allCases) { style in
                        ProfileSelectionRow(title: style.label, isSelected: travelStyle == style) {
                            travelStyle = style
                            activeSheet = nil
                        }
                    }
                }
                .presentationDetents([.medium, .large])

            case .defaultCurrency:
                ProfileSelectionSheet(
                    title: String(localized: "profile.settings.default_currency"),
                    searchText: $currencySearch,
                    onCancel: { activeSheet = nil }
                ) {
                    ForEach(filteredCurrencyCodes, id: \.self) { code in
                        ProfileSelectionRow(
                            title: "\(code) \(AppCurrencyCatalog.symbol(for: code))",
                            subtitle: AppCurrencyCatalog.displayName(for: code),
                            isSelected: defaultCurrencyCode == code
                        ) {
                            defaultCurrencyCode = code
                            activeSheet = nil
                        }
                    }
                }
                .presentationDetents([.large])
                .onAppear { currencySearch = "" }

            case .passportNationalities:
                CountryMultiSelectView(
                    title: String(localized: "profile.settings.sheet.nationalities_title"),
                    subtitle: String(localized: "profile.settings.sheet.nationalities_subtitle"),
                    selection: $passportNationalities,
                    excludedCodes: Self.passportSelectionExcludedCodes
                )

            }
        }
        .onChange(of: passportNationalities) { _, newValue in
            if let visaPassportCountryCode,
               !newValue.contains(visaPassportCountryCode) {
                self.visaPassportCountryCode = newValue.sorted().first
            } else if visaPassportCountryCode == nil {
                self.visaPassportCountryCode = newValue.sorted().first
            }
        }
    }

    private var settingsHeader: some View {
        HStack(spacing: 10) {
            Group {
                Button {
                    dismiss()
                } label: {
                    ZStack {
                        Theme.chromeIconButtonBackground(size: 44)
                        Image(systemName: "chevron.left")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.black)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("common.back"))
            }

            Text("profile.settings.title")
                .font(.headline)
                .foregroundStyle(Theme.ink)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .accessibilityAddTraits(.isHeader)

            Group {
                Button {
                    saveErrorMessage = nil
                    Task {
                        let result = await ProfileSettingsSaveCoordinator.handleSave(
                            profileVM: profileVM,
                            firstName: firstName,
                            lastName: lastName,
                            username: username,
                            defaultCurrencyCode: defaultCurrencyCode,
                            homeCountries: homeCountries,
                            passportNationalities: passportNationalities,
                            visaPassportCountryCode: visaPassportCountryCode,
                            languages: languages,
                            travelMode: travelMode,
                            travelStyle: travelStyle,
                            nextDestination: nextDestination,
                            currentCountry: currentCountry,
                            favoriteCountries: favoriteCountries,
                            selectedUIImage: selectedUIImage,
                            shouldRemoveAvatar: shouldRemoveAvatar,
                            setSaving: { isSavingProfile = $0 },
                            setAvatarUploading: { isUploadingAvatar = $0 },
                            setAvatarCleared: {
                                selectedUIImage = nil
                                shouldRemoveAvatar = false
                            }
                        )

                        switch result {
                        case .success:
                            currencyPreferenceStore.setDefaultCurrency(defaultCurrencyCode)
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) {
                                showSaveSuccess = true
                            }
                            usernameError = nil
                            saveErrorMessage = nil
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 2_000_000_000)
                                withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) {
                                    showSaveSuccess = false
                                }
                            }

                        case .usernameTaken:
                            usernameError = String(localized: "profile.settings.username_taken")
                            saveErrorMessage = nil

                        case .failure(let message):
                            usernameError = nil
                            saveErrorMessage = message
                        }
                    }
                } label: {
                    Group {
                        if isSavingProfile {
                            ProgressView()
                                .tint(.white)
                        } else {
                            Text("common.save")
                                .font(.subheadline.weight(.semibold))
                        }
                    }
                    .foregroundStyle(hasChanges && isFormValid ? Color.white : Theme.ink.opacity(0.62))
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
                    .background(
                        Capsule()
                            .fill(hasChanges && isFormValid ? Theme.accent : Color.white.opacity(0.68))
                    )
                }
                .buttonStyle(.plain)
                .disabled(!hasChanges || !isFormValid || isSavingProfile)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background {
            Theme.controlPaper
                .ignoresSafeArea(edges: .top)
        }
        .overlay(alignment: .bottom) {
            Divider().opacity(0.3)
        }
    }

    private var filteredCurrencyCodes: [String] {
        let query = currencySearch.trimmingCharacters(in: .whitespacesAndNewlines)
        let codes = AppCurrencyCatalog.supportedCodes.filter { code in
            query.isEmpty || code.localizedCaseInsensitiveContains(query)
                || AppCurrencyCatalog.displayName(for: code).localizedCaseInsensitiveContains(query)
                || AppCurrencyCatalog.symbol(for: code).contains(query)
        }
        return codes.sorted { lhs, rhs in
            if lhs == defaultCurrencyCode { return rhs != lhs }
            if rhs == defaultCurrencyCode { return false }
            return lhs < rhs
        }
    }

    private func settingsContent() -> some View {
        SettingsScrollContent(
            profileVM: profileVM,
            firstName: $firstName,
            lastName: $lastName,
            username: $username,
            homeCountries: $homeCountries,
            currentCountry: $currentCountry,
            favoriteCountries: $favoriteCountries,
            travelMode: $travelMode,
            travelStyle: $travelStyle,
            defaultCurrencyCode: $defaultCurrencyCode,
            passportNationalities: $passportNationalities,
            visaPassportCountryCode: $visaPassportCountryCode,
            languages: $languages,
            nextDestination: $nextDestination,
            showHomePicker: Binding(
                get: { false },
                set: { if $0 { activeSheet = .home } }
            ),
            showCurrentCountryPicker: Binding(
                get: { false },
                set: { if $0 { activeSheet = .currentCountry } }
            ),
            showFavoriteCountriesPicker: Binding(
                get: { false },
                set: { if $0 { activeSheet = .favoriteCountries } }
            ),
            showTravelModeDialog: Binding(
                get: { false },
                set: { if $0 { activeSheet = .travelMode } }
            ),
            showTravelStyleDialog: Binding(
                get: { false },
                set: { if $0 { activeSheet = .travelStyle } }
            ),
            showDefaultCurrencyPicker: Binding(
                get: { false },
                set: { if $0 { currencySearch = ""; activeSheet = .defaultCurrency } }
            ),
            showPassportNationalitiesPicker: Binding(
                get: { false },
                set: { if $0 { activeSheet = .passportNationalities } }
            ),
            showNextDestinationPicker: Binding(
                get: { false },
                set: { if $0 { activeSheet = .nextDestination } }
            ),
            showAddLanguage: Binding(
                get: { false },
                set: { if $0 { activeSheet = .addLanguage } }
            ),
            onEditLanguage: { activeSheet = .editLanguage($0) },
            selectedUIImage: $selectedUIImage,
            selectedPhotoItem: $selectedPhotoItem,
            isUploadingAvatar: isUploadingAvatar,
            shouldRemoveAvatar: shouldRemoveAvatar,
            usernameError: usernameError,
            onRemoveAvatar: { markAvatarForRemoval() },
            onLogout: {
                guard !isLoggingOut else { return }
                isLoggingOut = true
                dismiss()
                Task {
                    await sessionManager.signOut()
                    await MainActor.run {
                        isLoggingOut = false
                    }
                }
            },
            isLoggingOut: isLoggingOut
        )
        .background(
            Theme.pageBackground("travel4")
                .ignoresSafeArea()
        )
        .overlay(alignment: .top) {
            if let saveErrorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(saveErrorMessage)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.black)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color.white.opacity(0.97))
                .clipShape(Capsule())
                .shadow(radius: 8)
                .padding(.top, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
                .zIndex(1)
            } else if showSaveSuccess {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("profile.settings.updated")
                        .font(.subheadline.weight(.semibold))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color.white.opacity(0.96))
                .clipShape(Capsule())
                .shadow(radius: 8)
                .padding(.top, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
                .zIndex(1)
            }
        }
    }

    // MARK: - Display helpers

    private var homeCountriesDisplay: String {
        guard !homeCountries.isEmpty else { return String(localized: "profile.settings.not_set") }
        return homeCountries.sorted().map(countryCodeToFlag).joined(separator: " ")
    }

    private var nextDestinationDisplay: String {
        guard let nextDestination else { return String(localized: "profile.settings.not_set") }
        return countryCodeToFlag(nextDestination)
    }

    private func countryCodeToFlag(_ code: String) -> String {
        guard code.count == 2 else { return code }
        let base: UInt32 = 127397
        return code.unicodeScalars
            .compactMap { UnicodeScalar(base + $0.value) }
            .map { String($0) }
            .joined()
    }


    func markAvatarForRemoval() {
        selectedUIImage = nil
        selectedPhotoItem = nil
        shouldRemoveAvatar = true
    }

}


struct SettingsScrollContent: View {
    @EnvironmentObject private var sessionManager: SessionManager
    @ObservedObject var profileVM: ProfileViewModel

    @State private var showDeleteConfirmation = false
    @State private var isDeletingAccount = false

    @Binding var firstName: String
    @Binding var lastName: String
    @Binding var username: String
    @Binding var homeCountries: Set<String>
    @Binding var currentCountry: String?
    @Binding var favoriteCountries: [String]
    @Binding var travelMode: TravelMode?
    @Binding var travelStyle: TravelStyle?
    @Binding var defaultCurrencyCode: String
    @Binding var passportNationalities: Set<String>
    @Binding var visaPassportCountryCode: String?
    @Binding var languages: [LanguageEntry]
    @Binding var nextDestination: String?

    @Binding var showHomePicker: Bool
    @Binding var showCurrentCountryPicker: Bool
    @Binding var showFavoriteCountriesPicker: Bool
    @Binding var showTravelModeDialog: Bool
    @Binding var showTravelStyleDialog: Bool
    @Binding var showDefaultCurrencyPicker: Bool
    @Binding var showPassportNationalitiesPicker: Bool
    @Binding var showNextDestinationPicker: Bool
    @Binding var showAddLanguage: Bool
    let onEditLanguage: (UUID) -> Void

    @Binding var selectedUIImage: UIImage?
    @Binding var selectedPhotoItem: PhotosPickerItem?
    let isUploadingAvatar: Bool
    let shouldRemoveAvatar: Bool
    let usernameError: String?
    let onRemoveAvatar: () -> Void
    let onLogout: () -> Void
    let isLoggingOut: Bool

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                SectionCard {
                    VStack(spacing: 12) {
                        ProfileSettingsAvatarSection(
                            selectedUIImage: $selectedUIImage,
                            profileVM: profileVM,
                            selectedPhotoItem: $selectedPhotoItem,
                            isUploadingAvatar: isUploadingAvatar,
                            shouldRemoveAvatar: shouldRemoveAvatar,
                            onRemoveAvatar: onRemoveAvatar
                        )
                        .frame(maxWidth: .infinity)

                        VStack(alignment: .leading, spacing: 10) {
                            identityField("profile.settings.first_name", text: $firstName, contentType: .givenName)
                            identityField("profile.settings.last_name", text: $lastName, contentType: .familyName)

                            VStack(alignment: .leading, spacing: 5) {
                                Text("profile.settings.username")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.secondary)
                                HStack(spacing: 6) {
                                    Text("@").foregroundStyle(.secondary)
                                    TextField("profile.settings.username", text: $username)
                                        .textContentType(.username)
                                        .textInputAutocapitalization(.never)
                                        .autocorrectionDisabled(true)
                                }
                                .padding(.horizontal, 12)
                                .frame(minHeight: 46)
                                .background(.white, in: RoundedRectangle(cornerRadius: 12))
                            }

                            if let usernameError {
                                Text(usernameError)
                                    .font(.caption)
                                    .foregroundStyle(.red)
                            }
                        }
                    }
                }

                ProfileSettingsBackgroundSection(
                    homeCountries: homeCountries,
                    currentCountry: currentCountry,
                    favoriteCountries: favoriteCountries,
                    nextDestination: nextDestination,
                    showHomePicker: $showHomePicker,
                    showCurrentCountryPicker: $showCurrentCountryPicker,
                    showNextDestinationPicker: $showNextDestinationPicker,
                    showFavoriteCountriesPicker: $showFavoriteCountriesPicker
                )

                ProfileSettingsLanguagesSection(
                    languages: $languages,
                    showAddLanguage: $showAddLanguage,
                    onEditLanguage: onEditLanguage
                )

                ProfileSettingsPassportSection(
                    passportNationalities: $passportNationalities,
                    showPassportNationalitiesPicker: $showPassportNationalitiesPicker
                )

                ProfileSettingsTravelSection(
                    travelMode: $travelMode,
                    travelStyle: $travelStyle,
                    defaultCurrencyCode: $defaultCurrencyCode,
                    showTravelModeDialog: $showTravelModeDialog,
                    showTravelStyleDialog: $showTravelStyleDialog,
                    showDefaultCurrencyPicker: $showDefaultCurrencyPicker
                )

                // MARK: - Account Actions

                SectionCard {
                    VStack(spacing: 16) {

                        Button {
                            onLogout()
                        } label: {
                            HStack {
                                Image(systemName: "rectangle.portrait.and.arrow.right")
                                Text("profile.settings.log_out")
                                    .fontWeight(.semibold)
                                Spacer()
                            }
                            .foregroundStyle(.black)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .disabled(isLoggingOut)

                        Divider()

                        Button(role: .destructive) {
                            showDeleteConfirmation = true
                        } label: {
                            HStack {
                                Image(systemName: "trash")
                                Text("profile.settings.delete_account")
                                    .fontWeight(.semibold)
                                Spacer()
                            }
                            .foregroundStyle(.red)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .disabled(isDeletingAccount)
                        .confirmationDialog(
                            String(localized: "profile.settings.delete_confirmation"),
                            isPresented: $showDeleteConfirmation,
                            titleVisibility: .visible
                        ) {
                            Button(String(localized: "profile.settings.delete_account"), role: .destructive) {
                                Task {
                                    isDeletingAccount = true
                                    do {
                                        try await SupabaseManager.shared.deleteAccount()
                                        sessionManager.handleAccountDeleted()
                                    } catch {
                                    }
                                    isDeletingAccount = false
                                }
                            }

                            Button(String(localized: "common.cancel"), role: .cancel) {}
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }

            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 24)
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func identityField(_ label: LocalizedStringKey, text: Binding<String>, contentType: UITextContentType) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
            TextField(label, text: text)
                .textContentType(contentType)
                .padding(.horizontal, 12)
                .frame(minHeight: 46)
                .background(.white, in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

private struct ProfileSettingsPassportSection: View {
    @Binding var passportNationalities: Set<String>

    @Binding var showPassportNationalitiesPicker: Bool
    @State private var pendingDeletionCode: String?

    var body: some View {
        SectionCard(title: String(localized: "profile.settings.passports.title")) {
            VStack(alignment: .leading, spacing: 12) {
                Text("profile.settings.passports.subtitle")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)

                VStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 12) {
                            HStack(spacing: 10) {
                                Text("profile.settings.passports.saved")
                                    .foregroundStyle(.primary)

                                Button {
                                    showPassportNationalitiesPicker = true
                                } label: {
                                    Image(systemName: "plus")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(.primary)
                                        .frame(width: 44, height: 44)
                                        .background(Color.black.opacity(0.05))
                                        .clipShape(Circle())
                                }
                                .buttonStyle(.plain)
                            }

                            Spacer()
                        }

                        if passportNationalities.isEmpty {
                            Text("profile.settings.passports.empty")
                                .font(.system(size: 14))
                                .foregroundStyle(.secondary)
                        } else {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(sortedPassportCodes, id: \.self) { code in
                                        Button {
                                            pendingDeletionCode = code
                                        } label: {
                                            Text(CountrySelectionFormatter.label(for: code))
                                                .font(.system(size: 13, weight: .medium))
                                                .foregroundStyle(.black.opacity(0.82))
                                                .padding(.horizontal, 12)
                                                .frame(minHeight: 44)
                                                .background(Color.black.opacity(0.05))
                                                .clipShape(Capsule())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .padding(.vertical, 14)
                }
            }
        }
        .confirmationDialog(
            deletionDialogTitle,
            isPresented: Binding(
                get: { pendingDeletionCode != nil },
                set: { if !$0 { pendingDeletionCode = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let code = pendingDeletionCode {
                Button(String(format: String(localized: "profile.settings.passports.delete_format"), locale: AppDisplayLocale.current, CountrySelectionFormatter.localizedName(for: code)), role: .destructive) {
                    passportNationalities.remove(code)
                    pendingDeletionCode = nil
                }
            }

            Button(String(localized: "common.cancel"), role: .cancel) {
                pendingDeletionCode = nil
            }
        }
    }

    private var sortedPassportCodes: [String] {
        passportNationalities.sorted()
    }

    private var deletionDialogTitle: String {
        guard let pendingDeletionCode else { return String(localized: "profile.settings.passports.delete_title") }
        return CountrySelectionFormatter.localizedName(for: pendingDeletionCode)
    }
}
