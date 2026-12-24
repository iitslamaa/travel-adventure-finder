//
//  FriendService.swift
//  TravelScoreriOS
//

import Foundation
import Supabase
import PostgREST

private enum FriendServiceDebugLog {
    static func message(_ text: @autoclosure () -> String) {
        SocialFeedDebug.log("friend.service.\(text())")
    }

    static func duration(since start: Date) -> String {
        "\(Int(Date().timeIntervalSince(start) * 1000))ms"
    }

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()
}

private struct FriendRow: Decodable {
    let user_id: UUID
    let friend_id: UUID
}

private struct FriendProfileRow: Decodable {
    let id: UUID
    let username: String
    let full_name: String?
    let first_name: String?
    let last_name: String?
    let avatar_url: String?
    let homeCountryCodes: [String]?
    let friend_count: Int?

    enum CodingKeys: String, CodingKey {
        case id
        case username
        case full_name
        case first_name
        case last_name
        case avatar_url
        case homeCountryCodes = "lived_countries"
        case friend_count
    }

    var profile: Profile {
        Profile(
            id: id,
            username: username,
            fullName: full_name ?? "",
            firstName: first_name,
            lastName: last_name,
            avatarUrl: avatar_url,
            languages: [],
            livedCountries: homeCountryCodes ?? [],
            travelStyle: [],
            travelMode: [],
            nextDestination: nil,
            defaultCurrencyCode: nil,
            currentCountry: nil,
            favoriteCountries: nil,
            onboardingCompleted: nil,
            friendCount: friend_count ?? 0
        )
    }
}

@MainActor
final class FriendService {
    private static let friendProfileSelect = """
        id,
        username,
        full_name,
        first_name,
        last_name,
        avatar_url,
        lived_countries,
        friend_count
    """

    private static var friendsCache: [UUID: [Profile]] = [:]
    private static var inFlightFriendFetches: [UUID: Task<[Profile], Error>] = [:]
    private static var incomingRequestsCache: [UUID: [Profile]] = [:]
    private static var inFlightIncomingRequestFetches: [UUID: Task<[Profile], Error>] = [:]
    private static var incomingRequestCountCache: [UUID: Int] = [:]
    private static var inFlightIncomingRequestCounts: [UUID: Task<Int, Error>] = [:]

    private let supabase: SupabaseManager

    init(supabase: SupabaseManager) {
        self.supabase = supabase
    }

    convenience init() {
        self.init(supabase: .shared)
    }

    // MARK: - Friends


    func fetchFriends(for userId: UUID, forceRefresh: Bool = false) async throws -> [Profile] {
        if !forceRefresh, let cachedFriends = Self.friendsCache[userId] {
            let preview = Self.profilePreview(cachedFriends)
            FriendServiceDebugLog.message("Friends cache hit user=\(userId.uuidString) count=\(cachedFriends.count) preview=[\(preview)]")
            return cachedFriends
        }

        if let inFlightFetch = Self.inFlightFriendFetches[userId] {
            FriendServiceDebugLog.message("Friends joined in-flight fetch user=\(userId.uuidString)")
            return try await inFlightFetch.value
        }

        let startedAt = Date()
        let fetchTask = Task<[Profile], Error> {
            let friendshipStartedAt = Date()

            // These queries are independent, so fetch both directions in parallel.
            let sentStartedAt = Date()
            async let sentResponse: PostgrestResponse<[FriendRow]> = supabase.client
                .from("friends")
                .select("user_id, friend_id")
                .eq("user_id", value: userId)
                .limit(1000)
                .execute()

            let receivedStartedAt = Date()
            async let receivedResponse: PostgrestResponse<[FriendRow]> = supabase.client
                .from("friends")
                .select("user_id, friend_id")
                .eq("friend_id", value: userId)
                .limit(1000)
                .execute()

            let sentRows = try await sentResponse.value
            FriendServiceDebugLog.message(
                "Friend sent rows fetched user=\(userId.uuidString) rows=\(sentRows.count) duration=\(FriendServiceDebugLog.duration(since: sentStartedAt))"
            )

            let receivedRows = try await receivedResponse.value
            FriendServiceDebugLog.message(
                "Friend received rows fetched user=\(userId.uuidString) rows=\(receivedRows.count) duration=\(FriendServiceDebugLog.duration(since: receivedStartedAt))"
            )

            let rows = sentRows + receivedRows
            FriendServiceDebugLog.message(
                "Friend rows fetched user=\(userId.uuidString) rows=\(rows.count) duration=\(FriendServiceDebugLog.duration(since: friendshipStartedAt)) total_duration=\(FriendServiceDebugLog.duration(since: startedAt))"
            )

            let dedupeStartedAt = Date()
            let friendIds: [UUID] = rows.map { row in
                row.user_id == userId ? row.friend_id : row.user_id
            }
            let uniqueFriendIds = Array(NSOrderedSet(array: friendIds)) as? [UUID] ?? []
            FriendServiceDebugLog.message(
                "Friend ids deduped user=\(userId.uuidString) raw=\(friendIds.count) unique=\(uniqueFriendIds.count) duration=\(FriendServiceDebugLog.duration(since: dedupeStartedAt))"
            )

            guard !uniqueFriendIds.isEmpty else {
                return []
            }

            let profilesStartedAt = Date()
            let profilesResponse: PostgrestResponse<[FriendProfileRow]> = try await supabase.client
                .from("profiles")
                .select(Self.friendProfileSelect)
                .in("id", values: uniqueFriendIds)
                .execute()
            let profiles = profilesResponse.value.map(\.profile)
            FriendServiceDebugLog.message(
                "Friend profiles fetched user=\(userId.uuidString) ids=\(uniqueFriendIds.count) profiles=\(profiles.count) duration=\(FriendServiceDebugLog.duration(since: profilesStartedAt)) total_duration=\(FriendServiceDebugLog.duration(since: startedAt))"
            )

            let orderingStartedAt = Date()
            let profilesById = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0) })
            let orderedProfiles = uniqueFriendIds.compactMap { profilesById[$0] }
            FriendServiceDebugLog.message(
                "Friend profiles ordered user=\(userId.uuidString) ordered=\(orderedProfiles.count) duration=\(FriendServiceDebugLog.duration(since: orderingStartedAt))"
            )
            return orderedProfiles
        }

        Self.inFlightFriendFetches[userId] = fetchTask

        do {
            let orderedProfiles = try await fetchTask.value
            Self.friendsCache[userId] = orderedProfiles
            if Self.inFlightFriendFetches[userId] == fetchTask {
                Self.inFlightFriendFetches[userId] = nil
            }
            FriendServiceDebugLog.message(
                "Friends fetched user=\(userId.uuidString) count=\(orderedProfiles.count) duration=\(FriendServiceDebugLog.duration(since: startedAt))"
            )
            return orderedProfiles
        } catch {
            if Self.inFlightFriendFetches[userId] == fetchTask {
                Self.inFlightFriendFetches[userId] = nil
            }
            throw error
        }
    }

    func cachedFriends(for userId: UUID) -> [Profile]? {
        Self.friendsCache[userId]
    }

    func cachedIncomingRequests(for userId: UUID) -> [Profile]? {
        Self.incomingRequestsCache[userId]
    }

    func cachedIncomingRequestCount(for userId: UUID) -> Int? {
        Self.incomingRequestCountCache[userId]
    }

    @discardableResult
    func refreshCachedProfile(_ profile: Profile) -> Int {
        Self.refreshCachedProfile(profile)
    }

    func isFriend(currentUserId: UUID, otherUserId: UUID) async throws -> Bool {
        let startedAt = Date()
        FriendServiceDebugLog.message(
            "relationship.is_friend.start current=\(currentUserId.uuidString) other=\(otherUserId.uuidString)"
        )
        let filter = "and(user_id.eq.\(currentUserId.uuidString),friend_id.eq.\(otherUserId.uuidString)),and(user_id.eq.\(otherUserId.uuidString),friend_id.eq.\(currentUserId.uuidString))"

        do {
            let response = try await supabase.client
                .from("friends")
                .select("id", count: .exact)
                .or(filter)
                .limit(1)
                .execute()
            let result = (response.count ?? 0) > 0
            FriendServiceDebugLog.message(
                "relationship.is_friend.end current=\(currentUserId.uuidString) other=\(otherUserId.uuidString) result=\(result) count=\(response.count ?? -1) duration=\(FriendServiceDebugLog.duration(since: startedAt))"
            )
            return result
        } catch {
            FriendServiceDebugLog.message(
                "relationship.is_friend.error current=\(currentUserId.uuidString) other=\(otherUserId.uuidString) duration=\(FriendServiceDebugLog.duration(since: startedAt)) error=\(SocialFeedDebug.describe(error))"
            )
            throw error
        }
    }

    func removeFriend(myUserId: UUID, otherUserId: UUID) async throws {

        let filter = "and(user_id.eq.\(myUserId.uuidString),friend_id.eq.\(otherUserId.uuidString)),and(user_id.eq.\(otherUserId.uuidString),friend_id.eq.\(myUserId.uuidString))"

        try await supabase.client
            .from("friends")
            .delete()
            .or(filter)
            .execute()

        Self.invalidateFriendCaches(for: [myUserId, otherUserId])
    }

    func fetchMutualFriends(currentUserId: UUID, otherUserId: UUID, forceRefresh: Bool = false) async throws -> [Profile] {
        async let currentFriends = fetchFriends(for: currentUserId, forceRefresh: forceRefresh)
        async let otherFriends = fetchFriends(for: otherUserId, forceRefresh: forceRefresh)

        let current = try await currentFriends
        let other = try await otherFriends

        let currentSet = Set(current.map { $0.id })
        let mutual = other.filter { currentSet.contains($0.id) }
        return mutual.sorted { $0.username < $1.username }
    }

    // MARK: - Requests

    func fetchIncomingRequests(for myUserId: UUID, forceRefresh: Bool = false) async throws -> [Profile] {
        if !forceRefresh, let cachedRequests = Self.incomingRequestsCache[myUserId] {
            FriendServiceDebugLog.message("Incoming requests cache hit user=\(myUserId.uuidString) count=\(cachedRequests.count)")
            return cachedRequests
        }

        if let inFlightFetch = Self.inFlightIncomingRequestFetches[myUserId] {
            FriendServiceDebugLog.message("Incoming requests joined in-flight fetch user=\(myUserId.uuidString)")
            return try await inFlightFetch.value
        }

        let startedAt = Date()
        let fetchTask = Task<[Profile], Error> {
            let response: PostgrestResponse<[IncomingRequestJoinedRow]> = try await supabase.client
                .from("friend_requests")
                .select("""
                    id,
                    sender_id,
                    profiles!friend_requests_sender_id_fkey (
                        \(Self.friendProfileSelect)
                    )
                """)
                .eq("receiver_id", value: myUserId)
                .eq("status", value: "pending")
                .execute()

            return response.value.map { $0.profile }
        }

        Self.inFlightIncomingRequestFetches[myUserId] = fetchTask

        do {
            let profiles = try await fetchTask.value
            Self.incomingRequestsCache[myUserId] = profiles
            Self.incomingRequestCountCache[myUserId] = profiles.count
            if Self.inFlightIncomingRequestFetches[myUserId] == fetchTask {
                Self.inFlightIncomingRequestFetches[myUserId] = nil
            }
            FriendServiceDebugLog.message(
                "Incoming requests fetched user=\(myUserId.uuidString) count=\(profiles.count) duration=\(Int(Date().timeIntervalSince(startedAt) * 1000))ms"
            )
            return profiles
        } catch {
            if Self.inFlightIncomingRequestFetches[myUserId] == fetchTask {
                Self.inFlightIncomingRequestFetches[myUserId] = nil
            }
            throw error
        }
    }

    func fetchOutgoingRequests(for myUserId: UUID) async throws -> [Profile] {
        let startedAt = Date()
        let response: PostgrestResponse<[OutgoingRequestJoinedRow]> = try await supabase.client
            .from("friend_requests")
            .select("""
                id,
                receiver_id,
                profiles!friend_requests_receiver_id_fkey (
                    \(Self.friendProfileSelect)
                )
            """)
            .eq("sender_id", value: myUserId)
            .eq("status", value: "pending")
            .execute()

        let profiles = response.value.map(\.profile)
        FriendServiceDebugLog.message(
            "Outgoing requests fetched user=\(myUserId.uuidString) count=\(profiles.count) duration=\(Int(Date().timeIntervalSince(startedAt) * 1000))ms"
        )
        return profiles
    }

    func incomingRequestCount(for myUserId: UUID, forceRefresh: Bool = false) async throws -> Int {
        if !forceRefresh, let cachedCount = Self.incomingRequestCountCache[myUserId] {
            FriendServiceDebugLog.message("Incoming request count cache hit user=\(myUserId.uuidString) count=\(cachedCount)")
            return cachedCount
        }

        if let inFlightCount = Self.inFlightIncomingRequestCounts[myUserId] {
            FriendServiceDebugLog.message("Incoming request count joined in-flight fetch user=\(myUserId.uuidString)")
            return try await inFlightCount.value
        }

        struct RequestIDRow: Decodable { let id: UUID }

        let startedAt = Date()
        let fetchTask = Task<Int, Error> {
            let response: PostgrestResponse<[RequestIDRow]> = try await supabase.client
                .from("friend_requests")
                .select("id")
                .eq("receiver_id", value: myUserId)
                .eq("status", value: "pending")
                .limit(1000)
                .execute()
            return response.value.count
        }

        Self.inFlightIncomingRequestCounts[myUserId] = fetchTask

        do {
            let count = try await fetchTask.value
            Self.incomingRequestCountCache[myUserId] = count
            if Self.inFlightIncomingRequestCounts[myUserId] == fetchTask {
                Self.inFlightIncomingRequestCounts[myUserId] = nil
            }
            FriendServiceDebugLog.message(
                "Incoming request count fetched user=\(myUserId.uuidString) count=\(count) duration=\(Int(Date().timeIntervalSince(startedAt) * 1000))ms"
            )
            return count
        } catch {
            if Self.inFlightIncomingRequestCounts[myUserId] == fetchTask {
                Self.inFlightIncomingRequestCounts[myUserId] = nil
            }
            throw error
        }
    }

    func fetchPendingRequestCount(for userId: UUID) async throws -> Int {
        try await incomingRequestCount(for: userId, forceRefresh: true)
    }

    func hasIncomingRequest(from otherUserId: UUID, to myUserId: UUID) async throws -> Bool {
        let startedAt = Date()
        FriendServiceDebugLog.message(
            "relationship.incoming_request.start current=\(myUserId.uuidString) other=\(otherUserId.uuidString)"
        )

        struct RequestIDRow: Decodable { let id: UUID }

        do {
            let response: PostgrestResponse<[RequestIDRow]> = try await supabase.client
                .from("friend_requests")
                .select("id")
                .eq("sender_id", value: otherUserId)
                .eq("receiver_id", value: myUserId)
                .eq("status", value: "pending")
                .limit(1)
                .execute()

            let result = !response.value.isEmpty
            FriendServiceDebugLog.message(
                "relationship.incoming_request.end current=\(myUserId.uuidString) other=\(otherUserId.uuidString) result=\(result) rows=\(response.value.count) duration=\(FriendServiceDebugLog.duration(since: startedAt))"
            )
            return result
        } catch {
            FriendServiceDebugLog.message(
                "relationship.incoming_request.error current=\(myUserId.uuidString) other=\(otherUserId.uuidString) duration=\(FriendServiceDebugLog.duration(since: startedAt)) error=\(SocialFeedDebug.describe(error))"
            )
            throw error
        }
    }

    func hasSentRequest(from myUserId: UUID, to otherUserId: UUID) async throws -> Bool {
        let startedAt = Date()
        FriendServiceDebugLog.message(
            "relationship.sent_request.start current=\(myUserId.uuidString) other=\(otherUserId.uuidString)"
        )

        struct RequestIDRow: Decodable { let id: UUID }

        do {
            let response: PostgrestResponse<[RequestIDRow]> = try await supabase.client
                .from("friend_requests")
                .select("id")
                .eq("sender_id", value: myUserId)
                .eq("receiver_id", value: otherUserId)
                .eq("status", value: "pending")
                .limit(1)
                .execute()

            let result = !response.value.isEmpty
            FriendServiceDebugLog.message(
                "relationship.sent_request.end current=\(myUserId.uuidString) other=\(otherUserId.uuidString) result=\(result) rows=\(response.value.count) duration=\(FriendServiceDebugLog.duration(since: startedAt))"
            )
            return result
        } catch {
            FriendServiceDebugLog.message(
                "relationship.sent_request.error current=\(myUserId.uuidString) other=\(otherUserId.uuidString) duration=\(FriendServiceDebugLog.duration(since: startedAt)) error=\(SocialFeedDebug.describe(error))"
            )
            throw error
        }
    }

    func fetchRelationshipState(currentUserId: UUID, otherUserId: UUID) async throws -> RelationshipState {
        let startedAt = Date()
        FriendServiceDebugLog.message(
            "Relationship state fetch start current=\(currentUserId.uuidString) other=\(otherUserId.uuidString)"
        )
        if currentUserId == otherUserId {
            FriendServiceDebugLog.message(
                "Relationship state self current=\(currentUserId.uuidString) duration=\(FriendServiceDebugLog.duration(since: startedAt))"
            )
            return .selfProfile
        }

        async let isFriendValue = isFriend(currentUserId: currentUserId, otherUserId: otherUserId)
        async let hasIncomingValue = hasIncomingRequest(from: otherUserId, to: currentUserId)
        async let hasSentValue = hasSentRequest(from: currentUserId, to: otherUserId)

        if try await isFriendValue {
            FriendServiceDebugLog.message(
                "Relationship state result current=\(currentUserId.uuidString) other=\(otherUserId.uuidString) state=friends duration=\(FriendServiceDebugLog.duration(since: startedAt))"
            )
            return .friends
        }

        if try await hasIncomingValue {
            FriendServiceDebugLog.message(
                "Relationship state result current=\(currentUserId.uuidString) other=\(otherUserId.uuidString) state=requestReceived duration=\(FriendServiceDebugLog.duration(since: startedAt))"
            )
            return .requestReceived
        }

        if try await hasSentValue {
            FriendServiceDebugLog.message(
                "Relationship state result current=\(currentUserId.uuidString) other=\(otherUserId.uuidString) state=requestSent duration=\(FriendServiceDebugLog.duration(since: startedAt))"
            )
            return .requestSent
        }

        FriendServiceDebugLog.message(
            "Relationship state result current=\(currentUserId.uuidString) other=\(otherUserId.uuidString) state=none duration=\(FriendServiceDebugLog.duration(since: startedAt))"
        )
        return .none
    }

    func sendFriendRequest(from myUserId: UUID, to otherUserId: UUID) async throws {
        guard myUserId != otherUserId else {
            return
        }

        do {
            if try await isFriend(currentUserId: myUserId, otherUserId: otherUserId) {
                
                return
            }

            if try await hasIncomingRequest(from: otherUserId, to: myUserId) {
                
                return
            }

            if try await hasSentRequest(from: myUserId, to: otherUserId) {
                
                return
            }

            struct FriendRequestInsert: Encodable {
                let sender_id: UUID
                let receiver_id: UUID
                let status: String
            }

            let payload = FriendRequestInsert(
                sender_id: myUserId,
                receiver_id: otherUserId,
                status: "pending"
            )

            

            try await supabase.client
                .from("friend_requests")
                .insert(payload)
                .execute()

            Self.invalidateRequestCaches(for: [myUserId, otherUserId])

        } catch {
            throw error
        }
    }

    func cancelRequest(from myUserId: UUID, to otherUserId: UUID) async throws {
        do {
            try await supabase.client
                .from("friend_requests")
                .delete()
                .eq("sender_id", value: myUserId)
                .eq("receiver_id", value: otherUserId)
                .eq("status", value: "pending")
                .execute()

            Self.invalidateRequestCaches(for: [myUserId, otherUserId])

        } catch {
            throw error
        }
    }

    func acceptRequest(myUserId: UUID, from otherUserId: UUID) async throws {
        

        // Remove pending request
        try await supabase.client
            .from("friend_requests")
            .delete()
            .eq("sender_id", value: otherUserId)
            .eq("receiver_id", value: myUserId)
            .execute()

        // Insert ONE friendship row
        try await supabase.client
            .from("friends")
            .insert([
                "user_id": myUserId,
                "friend_id": otherUserId
            ])
            .execute()

        Self.invalidateRequestCaches(for: [myUserId, otherUserId])
        Self.invalidateFriendCaches(for: [myUserId, otherUserId])
    }

    func rejectRequest(myUserId: UUID, from otherUserId: UUID) async throws {
        

        try await supabase.client
            .from("friend_requests")
            .delete()
            .eq("sender_id", value: otherUserId)
            .eq("receiver_id", value: myUserId)
            .execute()

        Self.invalidateRequestCaches(for: [myUserId, otherUserId])
    }

    private static func invalidateFriendCaches(for userIds: [UUID]) {
        for userId in userIds {
            let cachedCount = friendsCache[userId]?.count ?? 0
            FriendServiceDebugLog.message("Friends cache invalidated user=\(userId.uuidString) cached_count=\(cachedCount)")
            friendsCache[userId] = nil
            inFlightFriendFetches[userId]?.cancel()
            inFlightFriendFetches[userId] = nil
        }
    }

    @discardableResult
    private static func refreshCachedProfile(_ profile: Profile) -> Int {
        var changedEntries = 0
        var matchedEntries = 0

        for (cacheOwnerId, profiles) in friendsCache {
            var updatedProfiles = profiles
            var didReplace = false

            for index in updatedProfiles.indices where updatedProfiles[index].id == profile.id {
                let previous = updatedProfiles[index]
                updatedProfiles[index] = profile
                didReplace = true
                matchedEntries += 1

                if cachedProfileIdentityChanged(from: previous, to: profile) {
                    changedEntries += 1
                    FriendServiceDebugLog.message(
                        "Friends cache profile changed owner=\(cacheOwnerId.uuidString) profile=\(profile.id.uuidString) " +
                        "previous_username=\(logField(previous.username)) next_username=\(logField(profile.username)) " +
                        "previous_avatar=\(logField(previous.avatarUrl)) next_avatar=\(logField(profile.avatarUrl))"
                    )
                }
            }

            if didReplace {
                friendsCache[cacheOwnerId] = updatedProfiles
            }
        }

        for (cacheOwnerId, profiles) in incomingRequestsCache {
            var updatedProfiles = profiles
            var didReplace = false

            for index in updatedProfiles.indices where updatedProfiles[index].id == profile.id {
                let previous = updatedProfiles[index]
                updatedProfiles[index] = profile
                didReplace = true
                matchedEntries += 1

                if cachedProfileIdentityChanged(from: previous, to: profile) {
                    changedEntries += 1
                    FriendServiceDebugLog.message(
                        "Incoming request cache profile changed owner=\(cacheOwnerId.uuidString) profile=\(profile.id.uuidString) " +
                        "previous_username=\(logField(previous.username)) next_username=\(logField(profile.username)) " +
                        "previous_avatar=\(logField(previous.avatarUrl)) next_avatar=\(logField(profile.avatarUrl))"
                    )
                }
            }

            if didReplace {
                incomingRequestsCache[cacheOwnerId] = updatedProfiles
            }
        }

        if matchedEntries == 0 {
            FriendServiceDebugLog.message(
                "Cached profile refresh skipped profile=\(profile.id.uuidString) reason=no_cached_entries avatar=\(logField(profile.avatarUrl))"
            )
        } else if changedEntries == 0 {
            FriendServiceDebugLog.message(
                "Cached profile refresh unchanged profile=\(profile.id.uuidString) matched_entries=\(matchedEntries) avatar=\(logField(profile.avatarUrl))"
            )
        }

        return changedEntries
    }

    private static func cachedProfileIdentityChanged(from previous: Profile, to next: Profile) -> Bool {
        previous.username != next.username ||
            previous.fullName != next.fullName ||
            previous.firstName != next.firstName ||
            previous.lastName != next.lastName ||
            previous.avatarUrl != next.avatarUrl ||
            previous.friendCount != next.friendCount
    }

    private static func profilePreview(_ profiles: [Profile]) -> String {
        profiles.prefix(6)
            .map { profile in
                "\(profile.id.uuidString.prefix(8)):\(logField(profile.username)):\(logField(profile.avatarUrl))"
            }
            .joined(separator: ",")
    }

    private static func logField(_ value: String?) -> String {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "nil" : trimmed
    }

    private static func invalidateRequestCaches(for userIds: [UUID]) {
        for userId in userIds {
            incomingRequestsCache[userId] = nil
            inFlightIncomingRequestFetches[userId]?.cancel()
            inFlightIncomingRequestFetches[userId] = nil
            incomingRequestCountCache[userId] = nil
            inFlightIncomingRequestCounts[userId]?.cancel()
            inFlightIncomingRequestCounts[userId] = nil
        }
    }
}

private struct IncomingRequestJoinedRow: Decodable {
    let profileRow: FriendProfileRow
    enum CodingKeys: String, CodingKey { case profile = "profiles" }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        profileRow = try container.decode(FriendProfileRow.self, forKey: .profile)
    }

    var profile: Profile {
        profileRow.profile
    }
}

private struct OutgoingRequestJoinedRow: Decodable {
    let profileRow: FriendProfileRow
    enum CodingKeys: String, CodingKey { case profile = "profiles" }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        profileRow = try container.decode(FriendProfileRow.self, forKey: .profile)
    }

    var profile: Profile {
        profileRow.profile
    }
}
