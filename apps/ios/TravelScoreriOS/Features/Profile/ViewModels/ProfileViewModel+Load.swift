//
//  ProfileViewModel+Load.swift
//  TravelScoreriOS
//
//  Created by Lama Yassine on 2/19/26.
//

import Foundation
import Supabase
import Auth

extension ProfileViewModel {

    // MARK: - Load

    func load(generation: UUID) async {
        let loadStartedAt = Date()
        SocialFeedDebug.log(
            "profile.vm.load.enter user=\(userId.uuidString) generation=\(generation.uuidString) " +
            "active_generation=\(loadGeneration.uuidString) guest=\(isGuestMode)"
        )
        if isGuestMode {
            guard generation == loadGeneration else { return }
            SocialFeedDebug.log(
                "profile.vm.load.guest.start user=\(userId.uuidString) generation=\(generation.uuidString)"
            )
            profile = nil
            viewedTraveledCountries = []
            viewedBucketListCountries = []
            relationshipState = .none
            isFriend = false
            mutualLanguages = []
            mutualBucketCountries = []
            mutualTraveledCountries = []
            mutualFriends = []
            friends = []
            pendingRequestCount = 0
            passportPreferences = .empty
            computeOrderedLists()
            hasLoadedCoreData = true
            hasLoadedPassportContext = true
            isLoading = false
            errorMessage = nil
            SocialFeedDebug.log(
                "profile.vm.load.guest.finish user=\(userId.uuidString) generation=\(generation.uuidString) " +
                "duration=\(SocialFeedDebug.duration(since: loadStartedAt))"
            )
            return
        }

        let startingUserId = userId
        let viewerID = supabase.currentUserId
        let isOwnProfile = startingUserId == viewerID
        func isCurrent() -> Bool {
            !Task.isCancelled && generation == loadGeneration &&
                userId == startingUserId && supabase.currentUserId == viewerID
        }

        isLoading = profile?.id != startingUserId
        errorMessage = nil
        defer {
            if isCurrent() {
                isLoading = false
                isRelationshipLoading = false
            }
        }

        // Fetch independently: an unavailable list or passport must not hide a valid profile.
        async let profileResult = loadProfileTask(userId: startingUserId, generation: generation, isOwnProfile: isOwnProfile, useCache: false)
        async let traveledResult = try? loadTraveledTask(userId: startingUserId, generation: generation, useCache: false)
        async let bucketResult = try? loadBucketTask(userId: startingUserId, generation: generation, useCache: false)
        async let relationshipResult = try? loadRelationshipTask(userId: startingUserId, generation: generation, isOwnProfile: isOwnProfile)
        async let passportResult = try? loadPassportPreferencesTask(userId: startingUserId, generation: generation, isOwnProfile: isOwnProfile, useCache: false)

        do {
            let fetchedProfile = try await profileResult
            guard isCurrent() else { return }
            applyFetchedProfile(fetchedProfile, userId: startingUserId, isOwnProfile: isOwnProfile)
        } catch {
            guard isCurrent() else { return }
            errorMessage = error.localizedDescription
        }

        let relationship = await relationshipResult
        guard isCurrent() else { return }
        relationshipState = relationship ?? (isOwnProfile ? .selfProfile : .none)
        isFriend = relationshipState == .friends
        isRelationshipLoading = false
        if !isOwnProfile && relationship == nil {
            // Fail closed for private data when relationship verification fails.
            viewedBucketListCountries = []
            viewedTraveledCountries = []
            mutualLanguages = []
            mutualBucketCountries = []
            mutualTraveledCountries = []
            mutualFriends = []
        }

        let traveled = await traveledResult
        let bucket = await bucketResult
        let passports = await passportResult
        guard isCurrent() else { return }
        if isOwnProfile || relationship != nil {
            if let traveled { viewedTraveledCountries = traveled }
            if let bucket { viewedBucketListCountries = bucket }
        }
        if let passports {
            passportPreferences = passports
            hasLoadedPassportContext = true
        }
        hasLoadedCoreData = profile?.id == startingUserId
        isLoading = false
        computeOrderedLists()
        if hasLoadedCoreData && (isOwnProfile || relationship != nil) {
            await loadSecondaryData(generation: generation)
        }
    }

    private func logField(_ value: String?) -> String {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "nil" : trimmed
    }

    private func relationshipLogValue(_ state: RelationshipState) -> String {
        switch state {
        case .selfProfile:
            return "selfProfile"
        case .none:
            return "none"
        case .requestSent:
            return "requestSent"
        case .requestReceived:
            return "requestReceived"
        case .friends:
            return "friends"
        }
    }

    private func applyFetchedProfile(_ fetchedProfile: Profile, userId: UUID, isOwnProfile: Bool) {
        profile = fetchedProfile
        let changedFriendCacheEntries = friendService.refreshCachedProfile(fetchedProfile)
        SocialFeedDebug.log(
            "profile.load.profile_applied user=\(userId.uuidString) is_own=\(isOwnProfile) " +
            "username=\(logField(fetchedProfile.username)) avatar=\(logField(fetchedProfile.avatarUrl)) " +
            "\(profileDetailDebugSummary(fetchedProfile)) friend_cache_changes=\(changedFriendCacheEntries)"
        )
        if isOwnProfile, userId == supabase.currentUserId, let defaultCurrencyCode = fetchedProfile.defaultCurrencyCode {
            UserDefaults.standard.set(
                defaultCurrencyCode,
                forKey: "travelaf.default_currency_code"
            )
        }
    }

    private func profileDetailDebugSummary(_ profile: Profile) -> String {
        [
            "languages=\(profile.languages.count)",
            "lived=\(profile.livedCountries.count)",
            "travel_style=\(profile.travelStyle.count)",
            "travel_mode=\(profile.travelMode.count)",
            "next=\(logField(profile.nextDestination))",
            "current=\(logField(profile.currentCountry))",
            "favorites=\(profile.favoriteCountries?.count ?? 0)",
            "onboarding=\(profile.onboardingCompleted.map(String.init) ?? "nil")",
            "friend_count=\(profile.friendCount)"
        ].joined(separator: " ")
    }

    private func loadProfileTask(userId: UUID, generation: UUID, isOwnProfile: Bool, useCache: Bool) async throws -> Profile {
        let startedAt = Date()
        SocialFeedDebug.log(
            "profile.vm.load.profile_task.start user=\(userId.uuidString) generation=\(generation.uuidString) " +
            "own=\(isOwnProfile) use_cache=\(useCache)"
        )
        do {
            let profile = try await (isOwnProfile
                ? profileService.fetchOrCreateProfile(userId: userId, useCache: useCache)
                : profileService.fetchMyProfile(userId: userId, useCache: useCache))
            SocialFeedDebug.log(
                "profile.vm.load.profile_task.success user=\(userId.uuidString) generation=\(generation.uuidString) " +
                "duration=\(SocialFeedDebug.duration(since: startedAt)) fetched=\(profile.id.uuidString) " +
                profileDetailDebugSummary(profile)
            )
            return profile
        } catch {
            SocialFeedDebug.log(
                "profile.vm.load.profile_task.error user=\(userId.uuidString) generation=\(generation.uuidString) " +
                "duration=\(SocialFeedDebug.duration(since: startedAt)) error=\(SocialFeedDebug.describe(error))"
            )
            throw error
        }
    }

    private func loadTraveledTask(userId: UUID, generation: UUID, useCache: Bool) async throws -> Set<String> {
        let startedAt = Date()
        SocialFeedDebug.log(
            "profile.vm.load.traveled_task.start user=\(userId.uuidString) generation=\(generation.uuidString) use_cache=\(useCache)"
        )
        do {
            if useCache, let cached = profileService.cachedTraveledCountries(userId: userId) {
                SocialFeedDebug.log(
                    "profile.vm.load.traveled_task.cache_hit user=\(userId.uuidString) generation=\(generation.uuidString) " +
                    "duration=\(SocialFeedDebug.duration(since: startedAt)) count=\(cached.count)"
                )
                return cached
            }
            let traveled = try await profileService.fetchTraveledCountries(userId: userId)
            SocialFeedDebug.log(
                "profile.vm.load.traveled_task.success user=\(userId.uuidString) generation=\(generation.uuidString) " +
                "duration=\(SocialFeedDebug.duration(since: startedAt)) count=\(traveled.count)"
            )
            return traveled
        } catch {
            SocialFeedDebug.log(
                "profile.vm.load.traveled_task.error user=\(userId.uuidString) generation=\(generation.uuidString) " +
                "duration=\(SocialFeedDebug.duration(since: startedAt)) error=\(SocialFeedDebug.describe(error))"
            )
            throw error
        }
    }

    private func loadBucketTask(userId: UUID, generation: UUID, useCache: Bool) async throws -> Set<String> {
        let startedAt = Date()
        SocialFeedDebug.log(
            "profile.vm.load.bucket_task.start user=\(userId.uuidString) generation=\(generation.uuidString) use_cache=\(useCache)"
        )
        do {
            if useCache, let cached = profileService.cachedBucketListCountries(userId: userId) {
                SocialFeedDebug.log(
                    "profile.vm.load.bucket_task.cache_hit user=\(userId.uuidString) generation=\(generation.uuidString) " +
                    "duration=\(SocialFeedDebug.duration(since: startedAt)) \(SocialFeedDebug.countrySetSummary(cached))"
                )
                return cached
            }
            let bucket = try await profileService.fetchBucketListCountries(userId: userId)
            SocialFeedDebug.log(
                "profile.vm.load.bucket_task.success user=\(userId.uuidString) generation=\(generation.uuidString) " +
                "duration=\(SocialFeedDebug.duration(since: startedAt)) \(SocialFeedDebug.countrySetSummary(bucket))"
            )
            return bucket
        } catch {
            SocialFeedDebug.log(
                "profile.vm.load.bucket_task.error user=\(userId.uuidString) generation=\(generation.uuidString) " +
                "duration=\(SocialFeedDebug.duration(since: startedAt)) error=\(SocialFeedDebug.describe(error))"
            )
            throw error
        }
    }

    private func loadRelationshipTask(userId: UUID, generation: UUID, isOwnProfile: Bool) async throws -> RelationshipState {
        let startedAt = Date()
        SocialFeedDebug.log(
            "profile.vm.load.relationship_task.start user=\(userId.uuidString) generation=\(generation.uuidString) own=\(isOwnProfile)"
        )
        do {
            let relationship: RelationshipState = isOwnProfile ? .selfProfile : try await resolvedRelationshipState(for: userId)
            SocialFeedDebug.log(
                "profile.vm.load.relationship_task.success user=\(userId.uuidString) generation=\(generation.uuidString) " +
                "duration=\(SocialFeedDebug.duration(since: startedAt))"
            )
            return relationship
        } catch {
            SocialFeedDebug.log(
                "profile.vm.load.relationship_task.error user=\(userId.uuidString) generation=\(generation.uuidString) " +
                "duration=\(SocialFeedDebug.duration(since: startedAt)) error=\(SocialFeedDebug.describe(error))"
            )
            throw error
        }
    }

    private func loadPassportPreferencesTask(
        userId: UUID,
        generation: UUID,
        isOwnProfile: Bool,
        useCache: Bool
    ) async throws -> PassportPreferences {
        let startedAt = Date()
        SocialFeedDebug.log(
            "profile.vm.load.passport_task.start user=\(userId.uuidString) generation=\(generation.uuidString) " +
            "own=\(isOwnProfile) use_cache=\(useCache)"
        )
        do {
            if useCache, isOwnProfile, let cached = profileService.cachedPassportPreferences(userId: userId) {
                SocialFeedDebug.log(
                    "profile.vm.load.passport_task.cache_hit user=\(userId.uuidString) generation=\(generation.uuidString) " +
                    "duration=\(SocialFeedDebug.duration(since: startedAt)) nationalities=\(cached.nationalityCountryCodes.count)"
                )
                return cached
            }
            let preferences: PassportPreferences = isOwnProfile
                ? try await profileService.fetchPassportPreferences(userId: userId)
                : .empty
            SocialFeedDebug.log(
                "profile.vm.load.passport_task.success user=\(userId.uuidString) generation=\(generation.uuidString) " +
                "duration=\(SocialFeedDebug.duration(since: startedAt))"
            )
            return preferences
        } catch {
            SocialFeedDebug.log(
                "profile.vm.load.passport_task.error user=\(userId.uuidString) generation=\(generation.uuidString) " +
                "duration=\(SocialFeedDebug.duration(since: startedAt)) error=\(SocialFeedDebug.describe(error))"
            )
            throw error
        }
    }

    func refreshProfile() async {
        let generation = UUID()
        loadGeneration = generation
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            await self?.load(generation: generation)
        }
    }

    private func resolvedRelationshipState(for viewedUserId: UUID) async throws -> RelationshipState {
        if isGuestMode {
            return .none
        }

        _ = try? await supabase.client.auth.session

        guard let currentUserId = supabase.currentUserId else {
            return .none
        }

        return try await friendService.fetchRelationshipState(
            currentUserId: currentUserId,
            otherUserId: viewedUserId
        )
    }
}
