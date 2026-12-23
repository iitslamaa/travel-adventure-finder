//
//  PlanningView.swift
//  TravelScoreriOS
//
//  Created by Lama Yassine on 3/5/26.
//

import SwiftUI
import Combine
import CryptoKit
import EventKit
import EventKitUI
import UIKit
import NukeUI
import Supabase
import PostgREST

private enum TripPlannerDebugLog {
    nonisolated static func message(_ text: String) {
        #if DEBUG
        print("[TripPlanner] \(stamp()) \(text)")
        #endif
    }

    nonisolated static func userLabel(_ userId: UUID?) -> String {
        userId?.uuidString ?? "nil-user"
    }

    nonisolated static func tripLabel(_ trip: TripPlannerTrip) -> String {
        "\(trip.title) [\(trip.id.uuidString)]"
    }

    nonisolated static func tripsSummary(_ trips: [TripPlannerTrip]) -> String {
        let countries = trips.reduce(0) { $0 + $1.countryIds.count }
        let friends = trips.reduce(0) { $0 + $1.friendIds.count + $1.friends.count }
        let checklist = trips.reduce(0) {
            $0 + $1.overallChecklistItems.count + $1.dayPlans.reduce(0) { $0 + $1.checklistItems.count }
        }
        let dayPlans = trips.reduce(0) { $0 + $1.dayPlans.count }
        return "trips=\(trips.count) countries=\(countries) friends=\(friends) dayPlans=\(dayPlans) checklist=\(checklist)"
    }

    nonisolated static func tripDateSummary(_ trips: [TripPlannerTrip]) -> String {
        trips.prefix(12).map { trip in
            let start = trip.startDate.map { TripPlannerCivilDateCoding.debugString(from: $0) } ?? "nil"
            let end = trip.endDate.map { TripPlannerCivilDateCoding.debugString(from: $0) } ?? "nil"
            return "\(trip.title)[\(trip.id.uuidString.prefix(8))]=\(start)..\(end)"
        }.joined(separator: ";")
    }

    nonisolated static func participantLabels(for ids: [UUID]) -> String {
        ids.map(\.uuidString).joined(separator: ", ")
    }

    nonisolated static func durationText(since startTime: TimeInterval) -> String {
        String(format: "%.0fms", (Date().timeIntervalSinceReferenceDate - startTime) * 1000)
    }

    nonisolated static func probe(_ name: String, _ detail: String = "") {
        #if DEBUG
        let suffix = detail.isEmpty ? "" : " \(detail)"
        print("[TripPlanner] \(stamp()) \(name)\(suffix)")
        #endif
    }

    nonisolated private static func stamp() -> String {
        #if DEBUG
        let now = Date().timeIntervalSinceReferenceDate
        let thread = Thread.isMainThread ? "main" : "bg"
        return String(format: "t=%.3f thread=%@", now, thread)
        #else
        return ""
        #endif
    }

    nonisolated static func tripCardState(
        trip: TripPlannerTrip,
        ownerSnapshot: TripPlannerFriendSnapshot?,
        travelerCount: Int
    ) -> String {
        let ownerState: String
        if let ownerSnapshot {
            ownerState = "owner=\(ownerSnapshot.displayName)"
        } else if trip.ownerId != nil {
            ownerState = "owner=missing"
        } else {
            ownerState = "owner=none"
        }

        return "\(tripLabel(trip)) \(ownerState) travelers=\(travelerCount) countries=\(trip.countryIds.count)"
    }
}

private enum FlightPathDebugLog {
    nonisolated static func probe(_ name: String, _ detail: String = "") {
        #if DEBUG
        let suffix = detail.isEmpty ? "" : " \(detail)"
        print("[FlightPath] \(stamp()) \(name)\(suffix)")
        #endif
    }

    nonisolated static func durationText(since startTime: TimeInterval) -> String {
        String(format: "%.0fms", (Date().timeIntervalSinceReferenceDate - startTime) * 1000)
    }

    nonisolated private static func stamp() -> String {
        #if DEBUG
        let now = Date().timeIntervalSinceReferenceDate
        let thread = Thread.isMainThread ? "main" : "bg"
        return String(format: "t=%.3f thread=%@", now, thread)
        #else
        return ""
        #endif
    }
}

extension Notification.Name {
    static let sharedTripsUpdated = Notification.Name("sharedTripsUpdated")
}

struct SharedTripInboxEntry: Identifiable, Equatable {
    let trip: TripPlannerTrip

    var id: UUID { trip.id }
}

struct TripExpenseInboxEntry: Decodable, Identifiable {
    let id: UUID
    let tripId: UUID
    let message: String
    let avatarURL: String?
    let readAt: Date?
    let createdAt: Date

    enum CodingKeys: String, CodingKey {
        case id, message
        case tripId = "trip_id"
        case avatarURL = "avatar_url"
        case readAt = "read_at"
        case createdAt = "created_at"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        tripId = try container.decode(UUID.self, forKey: .tripId)
        message = try container.decode(String.self, forKey: .message)
        avatarURL = try container.decodeIfPresent(String.self, forKey: .avatarURL)
        readAt = try container.decodeFlexibleDateIfPresent(forKey: .readAt)
        createdAt = try container.decodeFlexibleDate(forKey: .createdAt)
    }
}

@MainActor
final class SharedTripInboxStore: ObservableObject {
    @Published private(set) var notifications: [SharedTripInboxEntry] = []
    @Published private(set) var expenseNotifications: [TripExpenseInboxEntry] = []

    private let supabase = SupabaseManager.shared
    private let syncService = TripPlannerSyncService(supabase: SupabaseManager.shared)
    private var cancellables = Set<AnyCancellable>()
    private var realtimeChannel: RealtimeChannelV2?
    private var realtimeTask: Task<Void, Never>?
    private var subscribedUserId: UUID?
    private var isRealtimeActive = false

    init() {
        TripPlannerDebugLog.probe("SharedTripInbox.init.start")
        observeAuthState()
        observeTripUpdates()
        TripPlannerDebugLog.probe("SharedTripInbox.init.end")
    }

    var pendingCount: Int {
        notifications.count + expenseNotifications.filter { $0.readAt == nil }.count
    }

    func refreshExpenseInbox() async {
        guard let userId = supabase.currentUserId else {
            expenseNotifications = []
            return
        }
        do {
            let entries: [TripExpenseInboxEntry] = try await supabase.client
                .rpc("list_trip_expense_inbox").execute().value
            guard supabase.currentUserId == userId else { return }
            expenseNotifications = entries
        } catch {
            // Older backends don't yet have the inbox RPC. Shared-trip invites
            // continue to work while the migration is being rolled out.
        }
    }

    func markExpenseSeen(id: UUID) async {
        guard supabase.currentUserId != nil else { return }
        do {
            try await supabase.client.rpc("mark_trip_expense_inbox_read",
                params: ["p_event_id": id.uuidString]).execute()
            await refreshExpenseInbox()
        } catch { }
    }

    func refresh() async {
        let start = Date().timeIntervalSinceReferenceDate
        guard let userId = supabase.currentUserId else {
            notifications = []
            expenseNotifications = []
            TripPlannerDebugLog.probe(
                "SharedTripInbox.refresh.no_user",
                "duration=\(TripPlannerDebugLog.durationText(since: start))"
            )
            return
        }

        TripPlannerDebugLog.probe(
            "SharedTripInbox.refresh.start",
            "user=\(TripPlannerDebugLog.userLabel(userId))"
        )

        do {
            let trips = try await syncService.fetchTrips(userId: userId)
            guard supabase.currentUserId == userId else { return }
            applyPrefetchedTrips(trips, for: userId)
            await refreshExpenseInbox()
            TripPlannerDebugLog.probe(
                "SharedTripInbox.refresh.end",
                "duration=\(TripPlannerDebugLog.durationText(since: start)) fetched=\(trips.count) pending=\(notifications.count)"
            )
        } catch {
            notifications = []
            TripPlannerDebugLog.probe(
                "SharedTripInbox.refresh.failed",
                "duration=\(TripPlannerDebugLog.durationText(since: start)) error=\(String(describing: error))"
            )
        }
    }

    func refresh(using trips: [TripPlannerTrip], userId: UUID) {
        let start = Date().timeIntervalSinceReferenceDate
        applyPrefetchedTrips(trips, for: userId)
        Task { await refreshExpenseInbox() }
        TripPlannerDebugLog.probe(
            "SharedTripInbox.refresh.prefetched",
            "user=\(TripPlannerDebugLog.userLabel(userId)) trips=\(trips.count) pending=\(notifications.count) duration=\(TripPlannerDebugLog.durationText(since: start))"
        )
    }

    func markSeen(tripId: UUID) {
        guard let userId = supabase.currentUserId else { return }

        var ids = seenSharedTripIDs(for: userId)
        ids.insert(tripId.uuidString)
        UserDefaults.standard.set(Array(ids), forKey: seenKey(for: userId))
        notifications.removeAll { $0.trip.id == tripId }
    }

    private func observeAuthState() {
        supabase.authStatePublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                guard let self else { return }
                Task {
                    self.expenseNotifications = []
                    await self.updateRealtimeConnection(isActive: self.isRealtimeActive)
                    await self.refresh()
                }
            }
            .store(in: &cancellables)
    }

    private func observeTripUpdates() {
        NotificationCenter.default.publisher(for: .sharedTripsUpdated)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                Task {
                    await self.refresh()
                }
            }
            .store(in: &cancellables)
    }

    private func seenSharedTripIDs(for userId: UUID) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: seenKey(for: userId)) ?? [])
    }

    private func applyPrefetchedTrips(_ trips: [TripPlannerTrip], for userId: UUID) {
        let seenTripIDs = seenSharedTripIDs(for: userId)

        notifications = trips
            .filter { trip in
                trip.ownerId != nil
                    && trip.ownerId != userId
                    && !seenTripIDs.contains(trip.id.uuidString)
            }
            .sorted { $0.updatedAt > $1.updatedAt }
            .map(SharedTripInboxEntry.init)

        TripPlannerDebugLog.message(
            "Inbox refresh for \(TripPlannerDebugLog.userLabel(userId)) fetched \(trips.count) trips, pending notifications=\(notifications.count)"
        )
    }

    private func seenKey(for userId: UUID) -> String {
        "trip_planner_seen_shared_trip_ids_\(userId.uuidString)"
    }

    func updateRealtimeConnection(isActive: Bool) async {
        isRealtimeActive = isActive

        guard isActive else {
            await tearDownRealtimeSubscription()
            return
        }

        await configureRealtimeSubscription()
    }

    private func configureRealtimeSubscription() async {
        guard let userId = supabase.currentUserId else { return }
        guard realtimeChannel == nil || subscribedUserId != userId else { return }

        await tearDownRealtimeSubscription()

        TripPlannerDebugLog.message("Configuring realtime subscription for \(TripPlannerDebugLog.userLabel(userId))")

        let channel = supabase.client.channel("shared-trip-inbox-\(userId.uuidString)")
        let changes = channel.postgresChange(
            AnyAction.self,
            schema: "public",
            table: "user_trip_plans",
            filter: .eq("user_id", value: userId)
        )

        do {
            try await channel.subscribeWithError()
            realtimeChannel = channel
            subscribedUserId = userId
            TripPlannerDebugLog.message("Realtime subscribed for \(TripPlannerDebugLog.userLabel(userId))")
            realtimeTask = Task {
                for await _ in changes {
                    guard !Task.isCancelled else { break }
                    TripPlannerDebugLog.message("Realtime change received for \(TripPlannerDebugLog.userLabel(userId))")
                    await TripPlannerSyncService.invalidateCache(for: [userId])
                    await MainActor.run {
                        NotificationCenter.default.post(name: .sharedTripsUpdated, object: nil)
                    }
                }
            }
        } catch {
            await supabase.client.removeChannel(channel)
        }
    }

    private func tearDownRealtimeSubscription() async {
        realtimeTask?.cancel()
        realtimeTask = nil

        if let realtimeChannel {
            await supabase.client.removeChannel(realtimeChannel)
            self.realtimeChannel = nil
        }

        subscribedUserId = nil
    }

    deinit {
        let channel = realtimeChannel
        let client = supabase.client
        realtimeTask?.cancel()
        if let channel {
            Task {
                await client.removeChannel(channel)
            }
        }
    }
}

enum PlanningListKind {
    case bucket
    case visited

    var title: String {
        switch self {
        case .bucket: return String(localized: "planning.bucket_list.title")
        case .visited: return String(localized: "planning.visited.title")
        }
    }

    var shortTitle: String {
        switch self {
        case .bucket: return String(localized: "planning.list_kind.bucket.short")
        case .visited: return String(localized: "planning.list_kind.visited.short")
        }
    }

    var subtitle: String {
        switch self {
        case .bucket: return String(localized: "planning.bucket_list.subtitle")
        case .visited: return String(localized: "planning.visited.subtitle")
        }
    }

    var icon: String {
        switch self {
        case .bucket: return "bookmark"
        case .visited: return "checkmark.circle"
        }
    }

    var filledIcon: String {
        switch self {
        case .bucket: return "bookmark.fill"
        case .visited: return "checkmark.circle.fill"
        }
    }

    var otherListLabel: String {
        switch self {
        case .bucket: return String(localized: "planning.list_kind.bucket.other_label")
        case .visited: return String(localized: "planning.list_kind.visited.other_label")
        }
    }

    var otherListName: String {
        switch self {
        case .bucket: return String(localized: "planning.list_kind.visited.short")
        case .visited: return String(localized: "planning.list_kind.bucket.short")
        }
    }

    var pickerTitle: String {
        switch self {
        case .bucket: return String(localized: "planning.list_kind.bucket.picker_title")
        case .visited: return String(localized: "planning.list_kind.visited.picker_title")
        }
    }

    var pickerSubtitle: String {
        switch self {
        case .bucket: return String(localized: "planning.list_kind.bucket.picker_subtitle")
        case .visited: return String(localized: "planning.list_kind.visited.picker_subtitle")
        }
    }

    var navigationTitle: String {
        switch self {
        case .bucket: return "🪣 \(String(localized: "planning.bucket_list.title"))"
        case .visited: return "🎒 \(String(localized: "planning.visited.title"))"
        }
    }

    var emptyTitle: String {
        switch self {
        case .bucket: return String(localized: "planning.list_kind.bucket.empty_title")
        case .visited: return String(localized: "planning.list_kind.visited.empty_title")
        }
    }

    var emptySystemImage: String {
        switch self {
        case .bucket: return "bookmark"
        case .visited: return "backpack"
        }
    }

    var emptyDescription: String {
        switch self {
        case .bucket: return String(localized: "planning.list_kind.bucket.empty_description")
        case .visited: return String(localized: "planning.list_kind.visited.empty_description")
        }
    }

    var tint: Color {
        switch self {
        case .bucket: return .yellow
        case .visited: return .green
        }
    }
}

struct PlanningView: View {

    var body: some View {
        ZStack {
            Theme.pageBackground("travel2")
                .ignoresSafeArea()

            ListsView()
                .background(.clear)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Lists Root

struct ListsView: View {
    @EnvironmentObject private var sharedTripInbox: SharedTripInboxStore
    @State private var scrollAnchor: String? = nil

    var body: some View {
        VStack(spacing: 0) {

            Theme.titleBanner(String(localized: "planning.title"))

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 24) {

                        NavigationLink {
                            BucketListView()
                        } label: {
                            PlanningCard(
                                title: String(localized: "planning.bucket_list.title"),
                                subtitle: String(localized: "planning.bucket_list.subtitle"),
                                icon: "bookmark"
                            )
                        }
                        .buttonStyle(.plain)

                        NavigationLink {
                            MyTravelsView()
                        } label: {
                            PlanningCard(
                                title: String(localized: "planning.visited.title"),
                                subtitle: String(localized: "planning.visited.subtitle"),
                                icon: "checkmark.circle"
                            )
                        }
                        .buttonStyle(.plain)

                        NavigationLink {
                            TripPlannerDebugProbeView("plan.destination_builder")
                            TripPlannerLazyDestination {
                                TripPlannerDebugProbeView("plan.lazy_destination_body")
                                TripPlannerView()
                                    .environmentObject(sharedTripInbox)
                            }
                        } label: {
                            PlanningCard(
                                title: String(localized: "planning.trip_planner.title"),
                                subtitle: String(localized: "planning.trip_planner.subtitle"),
                                icon: "airplane.departure"
                            )
                        }
                        .buttonStyle(.plain)
                        .simultaneousGesture(TapGesture().onEnded {
                            TripPlannerDebugLog.probe(
                                "plan.tap",
                                "pendingInbox=\(sharedTripInbox.notifications.count)"
                            )
                        })

                        NavigationLink {
                            FlightPathToolView()
                        } label: {
                            PlanningCard(
                                title: "Flight Paths",
                                subtitle: "Compare flexible multi-city flight routes",
                                icon: "point.topleft.down.curvedto.point.bottomright.up"
                            )
                        }
                        .buttonStyle(.plain)

                        Spacer(minLength: 20)
                    }
                    .id("planningListTop")
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, Theme.pageHorizontalInset)
                    .padding(.top, 18)
                }
                .scrollContentBackground(.hidden)
                .background(Color.clear)
                .safeAreaPadding(.bottom)
                .navigationBarTitleDisplayMode(.inline)
            }
        }
    }
}

// MARK: - Card

struct PlanningCard: View {

    let title: String
    let subtitle: String
    let icon: String

    var body: some View {
        Theme.featureCard(
            icon: icon,
            title: title,
            subtitle: subtitle
        ) {
            Image(systemName: "chevron.right")
                .foregroundColor(.black)
        }
    }
}

private struct FlightPathAirport: Identifiable, Hashable, Codable {
    let iata: String
    let cityName: String
    let airportName: String
    let countryCode: String
    let latitude: Double
    let longitude: Double

    var id: String { iata }
    var label: String { "\(iata) - \(cityName)" }
}

private struct FlightPathStopDraft: Identifiable, Equatable {
    let id = UUID()
    var query: String
    var minNights: String
    var maxNights: String
    var fixedDate: String
    var selectedAirportIATAs: Set<String> = []
    var selectedAirports: [FlightPathAirport] = []
}

private struct FlightPathResolvedStop: Identifiable, Hashable {
    let id: UUID
    let airports: [FlightPathAirport]
    let minNights: Int
    let maxNights: Int
    let fixedDate: Date?

    var airport: FlightPathAirport { airports[0] }
}

private struct FlightPathAirportSuggestion: Identifiable, Hashable, Codable {
    let cityName: String
    let countryCode: String?
    let airports: [FlightPathAirport]

    var id: String {
        "\(cityName)-\(countryCode ?? "")-\(airports.map(\.iata).joined(separator: "-"))"
    }
}

private struct FlightPathAirportSearchResponse: Decodable {
    let ok: Bool
    let error: String?
    let suggestions: [FlightPathAirportSuggestion]?
}

private struct FlightPathLeg: Identifiable, Hashable {
    let from: FlightPathAirport
    let to: FlightPathAirport
    let date: Date
    let distanceKm: Int

    var id: String {
        "\(from.iata)-\(to.iata)-\(FlightPathPlanner.format(date))"
    }
}

private struct FlightPathCandidateStop: Identifiable, Hashable {
    let stop: FlightPathResolvedStop
    let arrivalDate: Date
    let departureDate: Date
    let nights: Int

    var id: UUID { stop.id }
}

private struct FlightPathCandidate: Identifiable, Hashable {
    let id: String
    let startDate: Date
    let endDate: Date
    let tripDays: Int
    let routeDistanceKm: Int
    let score: Int
    let stops: [FlightPathCandidateStop]
    let legs: [FlightPathLeg]
}

private struct FlightPathSearchLegPayload: Encodable {
    let from: String
    let to: String
    let date: String
}

private struct FlightPathSearchPathPayload: Encodable {
    let id: String
    let legs: [FlightPathSearchLegPayload]
}

private struct FlightPathSearchPayload: Encodable {
    let market: String
    let locale: String
    let currency: String
    let adults: Int
    let cabinClass: String
    let paths: [FlightPathSearchPathPayload]
}

private struct FlightPathPricedLeg: Decodable, Identifiable, Hashable {
    let from: String
    let to: String
    let date: String
    let price: Double?
    let currency: String
    let deepLink: String?
    let provider: String?

    var id: String { "\(from)-\(to)-\(date)" }
}

private struct FlightPathPricedPath: Decodable, Identifiable, Hashable {
    let id: String
    let totalPrice: Double?
    let currency: String
    let legs: [FlightPathPricedLeg]
}

private struct FlightPathSearchResponse: Decodable {
    let ok: Bool
    let error: String?
    let pricedAt: String?
    let currency: String?
    let paths: [FlightPathPricedPath]?
}

private enum FlightPathSearchError: LocalizedError {
    case missingSupabaseConfig
    case server(String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .missingSupabaseConfig:
            return String(localized: "flight_paths.error.missing_config")
        case .server(let message):
            if message.localizedCaseInsensitiveContains("NOT_FOUND")
                || message.localizedCaseInsensitiveContains("function was not found")
            {
                return String(localized: "flight_paths.error.not_deployed")
            }
            if message.localizedCaseInsensitiveContains("Duffel access token")
                || message.localizedCaseInsensitiveContains("DUFFEL_ACCESS_TOKEN")
            {
                return String(localized: "flight_paths.error.missing_duffel_token")
            }
            return message
        case .invalidResponse:
            return String(localized: "flight_paths.error.invalid_response")
        }
    }
}

private enum FlightPathPricingService {
    static func search(paths: [FlightPathCandidate]) async throws -> [FlightPathPricedPath] {
        let startTime = Date().timeIntervalSinceReferenceDate
        guard
            let supabaseURLString = Bundle.main.object(forInfoDictionaryKey: "SUPABASE_URL") as? String,
            let supabaseURL = URL(string: supabaseURLString),
            let anonKey = Bundle.main.object(forInfoDictionaryKey: "SUPABASE_ANON_KEY") as? String
        else {
            FlightPathDebugLog.probe("search.missing_config")
            throw FlightPathSearchError.missingSupabaseConfig
        }

        let totalLegs = paths.reduce(0) { $0 + $1.legs.count }
        let functionURL = supabaseURL.appendingPathComponent("functions/v1/flight-path-search")
        FlightPathDebugLog.probe(
            "search.start",
            "url=\(functionURL.absoluteString) paths=\(paths.count) legs=\(totalLegs)"
        )

        let payload = FlightPathSearchPayload(
            market: "US",
            locale: "en-US",
            currency: "USD",
            adults: 1,
            cabinClass: "CABIN_CLASS_ECONOMY",
            paths: paths.map { candidate in
                FlightPathSearchPathPayload(
                    id: candidate.id,
                    legs: candidate.legs.map { leg in
                        FlightPathSearchLegPayload(
                            from: leg.from.iata,
                            to: leg.to.iata,
                            date: FlightPathPlanner.format(leg.date)
                        )
                    }
                )
            }
        )

        var request = URLRequest(url: functionURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 90
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(anonKey, forHTTPHeaderField: "apikey")

        if let session = try? await SupabaseManager.shared.client.auth.session {
            request.setValue("Bearer \(session.accessToken)", forHTTPHeaderField: "authorization")
        } else {
            request.setValue("Bearer \(anonKey)", forHTTPHeaderField: "authorization")
        }

        request.httpBody = try JSONEncoder().encode(payload)

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        let decoded = try? JSONDecoder().decode(FlightPathSearchResponse.self, from: data)
        let bodyPreview = String(data: data, encoding: .utf8)?
            .replacingOccurrences(of: "\n", with: " ")
            .prefix(240) ?? "non-utf8 body"

        FlightPathDebugLog.probe(
            "search.response",
            "status=\(status) duration=\(FlightPathDebugLog.durationText(since: startTime)) body=\(bodyPreview)"
        )

        guard (200..<300).contains(status), decoded?.ok == true else {
            let fallback = String(data: data, encoding: .utf8) ?? "Flight search failed."
            throw FlightPathSearchError.server(decoded?.error ?? fallback)
        }

        guard let paths = decoded?.paths else {
            FlightPathDebugLog.probe("search.invalid_response")
            throw FlightPathSearchError.invalidResponse
        }

        FlightPathDebugLog.probe(
            "search.success",
            "pricedPaths=\(paths.count) duration=\(FlightPathDebugLog.durationText(since: startTime))"
        )
        return paths
    }
}

private enum FlightPathAirportLookupService {
    static func search(query: String) async throws -> [FlightPathAirportSuggestion] {
        guard
            let supabaseURLString = Bundle.main.object(forInfoDictionaryKey: "SUPABASE_URL") as? String,
            let supabaseURL = URL(string: supabaseURLString),
            let anonKey = Bundle.main.object(forInfoDictionaryKey: "SUPABASE_ANON_KEY") as? String
        else {
            return []
        }

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return [] }

        var components = URLComponents(url: supabaseURL.appendingPathComponent("functions/v1/airport-search"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "query", value: trimmed)]
        guard let url = components?.url else { return [] }

        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue(anonKey, forHTTPHeaderField: "apikey")

        if let session = try? await SupabaseManager.shared.client.auth.session {
            request.setValue("Bearer \(session.accessToken)", forHTTPHeaderField: "authorization")
        } else {
            request.setValue("Bearer \(anonKey)", forHTTPHeaderField: "authorization")
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(status) else {
            return []
        }

        let decoded = try JSONDecoder().decode(FlightPathAirportSearchResponse.self, from: data)
        return decoded.ok ? (decoded.suggestions ?? []) : []
    }
}

private enum FlightPathPlanner {
    static let airports: [FlightPathAirport] = [
        .init(iata: "JFK", cityName: "New York", airportName: "John F. Kennedy International Airport", countryCode: "US", latitude: 40.6413, longitude: -73.7781),
        .init(iata: "LGA", cityName: "New York", airportName: "LaGuardia Airport", countryCode: "US", latitude: 40.7769, longitude: -73.8740),
        .init(iata: "EWR", cityName: "Newark", airportName: "Newark Liberty International Airport", countryCode: "US", latitude: 40.6895, longitude: -74.1745),
        .init(iata: "LAX", cityName: "Los Angeles", airportName: "Los Angeles International Airport", countryCode: "US", latitude: 33.9416, longitude: -118.4085),
        .init(iata: "BUR", cityName: "Los Angeles", airportName: "Hollywood Burbank Airport", countryCode: "US", latitude: 34.2007, longitude: -118.3587),
        .init(iata: "SFO", cityName: "San Francisco", airportName: "San Francisco International Airport", countryCode: "US", latitude: 37.6213, longitude: -122.3790),
        .init(iata: "ORD", cityName: "Chicago", airportName: "Chicago O'Hare International Airport", countryCode: "US", latitude: 41.9742, longitude: -87.9073),
        .init(iata: "MIA", cityName: "Miami", airportName: "Miami International Airport", countryCode: "US", latitude: 25.7959, longitude: -80.2870),
        .init(iata: "BOS", cityName: "Boston", airportName: "Boston Logan International Airport", countryCode: "US", latitude: 42.3656, longitude: -71.0096),
        .init(iata: "CDG", cityName: "Paris", airportName: "Charles de Gaulle Airport", countryCode: "FR", latitude: 49.0097, longitude: 2.5479),
        .init(iata: "ORY", cityName: "Paris", airportName: "Paris Orly Airport", countryCode: "FR", latitude: 48.7262, longitude: 2.3652),
        .init(iata: "LHR", cityName: "London", airportName: "Heathrow Airport", countryCode: "GB", latitude: 51.4700, longitude: -0.4543),
        .init(iata: "LGW", cityName: "London", airportName: "Gatwick Airport", countryCode: "GB", latitude: 51.1537, longitude: -0.1821),
        .init(iata: "STN", cityName: "London", airportName: "London Stansted Airport", countryCode: "GB", latitude: 51.8850, longitude: 0.2350),
        .init(iata: "AMS", cityName: "Amsterdam", airportName: "Amsterdam Airport Schiphol", countryCode: "NL", latitude: 52.3105, longitude: 4.7683),
        .init(iata: "MAD", cityName: "Madrid", airportName: "Adolfo Suarez Madrid-Barajas Airport", countryCode: "ES", latitude: 40.4983, longitude: -3.5676),
        .init(iata: "BCN", cityName: "Barcelona", airportName: "Barcelona-El Prat Airport", countryCode: "ES", latitude: 41.2974, longitude: 2.0833),
        .init(iata: "FCO", cityName: "Rome", airportName: "Leonardo da Vinci-Fiumicino Airport", countryCode: "IT", latitude: 41.8003, longitude: 12.2389),
        .init(iata: "ATH", cityName: "Athens", airportName: "Athens International Airport", countryCode: "GR", latitude: 37.9364, longitude: 23.9445),
        .init(iata: "IST", cityName: "Istanbul", airportName: "Istanbul Airport", countryCode: "TR", latitude: 41.2753, longitude: 28.7519),
        .init(iata: "BEY", cityName: "Beirut", airportName: "Beirut-Rafic Hariri International Airport", countryCode: "LB", latitude: 33.8209, longitude: 35.4884),
        .init(iata: "DXB", cityName: "Dubai", airportName: "Dubai International Airport", countryCode: "AE", latitude: 25.2532, longitude: 55.3657),
        .init(iata: "DWC", cityName: "Dubai", airportName: "Al Maktoum International Airport", countryCode: "AE", latitude: 24.8964, longitude: 55.1614),
        .init(iata: "HND", cityName: "Tokyo", airportName: "Tokyo Haneda Airport", countryCode: "JP", latitude: 35.5494, longitude: 139.7798),
        .init(iata: "NRT", cityName: "Tokyo", airportName: "Narita International Airport", countryCode: "JP", latitude: 35.7720, longitude: 140.3929),
        .init(iata: "ICN", cityName: "Seoul", airportName: "Incheon International Airport", countryCode: "KR", latitude: 37.4602, longitude: 126.4407),
        .init(iata: "SIN", cityName: "Singapore", airportName: "Singapore Changi Airport", countryCode: "SG", latitude: 1.3644, longitude: 103.9915)
    ]

    private static let metroAirportCodes: [String: [String]] = [
        "NEW YORK": ["JFK", "LGA", "EWR"],
        "NYC": ["JFK", "LGA", "EWR"],
        "NEWARK": ["EWR", "JFK", "LGA"],
        "LOS ANGELES": ["LAX", "BUR"],
        "LA": ["LAX", "BUR"],
        "PARIS": ["CDG", "ORY"],
        "LONDON": ["LHR", "LGW", "STN"],
        "LON": ["LHR", "LGW", "STN"],
        "DUBAI": ["DXB", "DWC"],
        "TOKYO": ["HND", "NRT"]
    ]

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    static func parseDate(_ value: String) -> Date? {
        formatter.date(from: value.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func format(_ date: Date) -> String {
        formatter.string(from: date)
    }

    static func addDays(_ days: Int, to date: Date) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return calendar.date(byAdding: .day, value: days, to: date) ?? date
    }

    static func daysBetween(_ startDate: Date, _ endDate: Date) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return calendar.dateComponents([.day], from: startDate, to: endDate).day ?? 0
    }

    static func airport(matching query: String) -> FlightPathAirport? {
        let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !normalized.isEmpty else { return nil }

        return airports.first { $0.iata == normalized }
            ?? airports.first { $0.cityName.uppercased() == normalized }
            ?? airports.first { $0.cityName.uppercased().contains(normalized) }
            ?? airports.first { $0.airportName.uppercased().contains(normalized) }
    }

    static func resolvedStops(from drafts: [FlightPathStopDraft]) -> [FlightPathResolvedStop] {
        drafts.compactMap { draft in
            let airports = airportOptions(for: draft)
            guard !airports.isEmpty else { return nil }
            let minNights = clampedInt(draft.minNights, fallback: 2, min: 1, max: 30)
            let maxNights = max(minNights, clampedInt(draft.maxNights, fallback: minNights, min: 1, max: 30))

            return FlightPathResolvedStop(
                id: draft.id,
                airports: airports,
                minNights: minNights,
                maxNights: maxNights,
                fixedDate: parseDate(draft.fixedDate)
            )
        }
    }

    static func airportOptions(for draft: FlightPathStopDraft) -> [FlightPathAirport] {
        if !draft.selectedAirports.isEmpty {
            if draft.selectedAirportIATAs.isEmpty {
                return draft.selectedAirports
            }
            let selected = draft.selectedAirports.filter { draft.selectedAirportIATAs.contains($0.iata) }
            if !selected.isEmpty { return selected }
        }

        if !draft.selectedAirportIATAs.isEmpty {
            let selected = airports.filter { draft.selectedAirportIATAs.contains($0.iata) }
            if !selected.isEmpty { return selected }
        }

        let query = draft.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        if let exactAirport = airports.first(where: { $0.iata == query.uppercased() }) {
            return [exactAirport]
        }

        if let grouped = airportOptions(forMetroOrCity: query), !grouped.isEmpty {
            return grouped
        }

        return airport(matching: query).map { [$0] } ?? []
    }

    static func airportDisplayOptions(for draft: FlightPathStopDraft) -> [FlightPathAirport] {
        if !draft.selectedAirports.isEmpty {
            return draft.selectedAirports
        }

        return airportOptions(for: draft)
    }

    static func airportOptions(forMetroOrCity query: String) -> [FlightPathAirport]? {
        let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if let codes = metroAirportCodes[normalized] {
            return codes.compactMap { code in airports.first { $0.iata == code } }
        }

        let cityMatches = airports.filter { $0.cityName.uppercased() == normalized }
        return cityMatches.isEmpty ? nil : cityMatches
    }

    static func airportOptions(forCityName cityName: String) -> [FlightPathAirport] {
        airportOptions(forMetroOrCity: cityName) ?? airports.filter { $0.cityName == cityName }
    }

    static func candidates(
        origin: FlightPathAirport?,
        stops: [FlightPathResolvedStop],
        startDate: Date?,
        targetDays: Int,
        dayFlex: Int,
        startFlex: Int,
        returnHome: Bool
    ) -> [FlightPathCandidate] {
        guard let origin, let startDate, stops.count >= 2 else { return [] }

        var candidates: [FlightPathCandidate] = []
        let routeOrders = permutations(stops, limit: 160)
        let startDates = (-startFlex...startFlex).map { addDays($0, to: startDate) }
        let minTripDays = max(1, targetDays - dayFlex)
        let maxTripDays = targetDays + dayFlex

        for route in routeOrders {
            for candidateStart in startDates {
                for nights in nightCombinations(route, limit: 260) {
                    for selectedAirports in airportSelections(for: route, limit: 80) {
                        var currentAirport = origin
                        var currentDate = candidateStart
                        var legs: [FlightPathLeg] = []
                        var candidateStops: [FlightPathCandidateStop] = []
                        var routeDistance = 0
                        var fixedPenalty = 0

                        for (index, stop) in route.enumerated() {
                            let selectedAirport = selectedAirports[index]
                            let activeStop = FlightPathResolvedStop(
                                id: stop.id,
                                airports: [selectedAirport],
                                minNights: stop.minNights,
                                maxNights: stop.maxNights,
                                fixedDate: stop.fixedDate
                            )

                            let legDistance = distanceKm(from: currentAirport, to: selectedAirport)
                            legs.append(FlightPathLeg(from: currentAirport, to: selectedAirport, date: currentDate, distanceKm: legDistance))
                            routeDistance += legDistance

                            let arrivalDate = currentDate
                            let departureDate = addDays(nights[index], to: arrivalDate)
                            if let fixedDate = stop.fixedDate, !(fixedDate >= arrivalDate && fixedDate < departureDate) {
                                fixedPenalty += 80_000
                            }

                            candidateStops.append(
                                FlightPathCandidateStop(
                                    stop: activeStop,
                                    arrivalDate: arrivalDate,
                                    departureDate: departureDate,
                                    nights: nights[index]
                                )
                            )

                            currentAirport = selectedAirport
                            currentDate = departureDate
                        }

                        if returnHome {
                            let returnDistance = distanceKm(from: currentAirport, to: origin)
                            legs.append(FlightPathLeg(from: currentAirport, to: origin, date: currentDate, distanceKm: returnDistance))
                            routeDistance += returnDistance
                        }

                        let tripDays = max(1, daysBetween(candidateStart, currentDate))
                        guard tripDays >= minTripDays && tripDays <= maxTripDays else { continue }

                        let durationPenalty = abs(tripDays - targetDays) * 1200
                        let longLegPenalty = legs.filter { $0.distanceKm > 7_000 }.count * 900
                        let score = routeDistance + durationPenalty + longLegPenalty + fixedPenalty
                        let routeCodes = selectedAirports.map(\.iata).joined(separator: "-")
                        let id = "\(format(candidateStart))-\(routeCodes)-\(nights.map(String.init).joined(separator: "-"))"

                        candidates.append(
                            FlightPathCandidate(
                                id: id,
                                startDate: candidateStart,
                                endDate: currentDate,
                                tripDays: tripDays,
                                routeDistanceKm: routeDistance,
                                score: score,
                                stops: candidateStops,
                                legs: legs
                            )
                        )
                    }
                }
            }
        }

        return candidates
            .sorted { lhs, rhs in
                lhs.score == rhs.score
                    ? lhs.routeDistanceKm < rhs.routeDistanceKm
                    : lhs.score < rhs.score
            }
            .prefix(8)
            .map { $0 }
    }

    private static func airportSelections(for stops: [FlightPathResolvedStop], limit: Int) -> [[FlightPathAirport]] {
        var results: [[FlightPathAirport]] = []

        func walk(index: Int, path: [FlightPathAirport]) {
            guard results.count < limit else { return }
            guard index < stops.count else {
                results.append(path)
                return
            }

            for airport in stops[index].airports {
                walk(index: index + 1, path: path + [airport])
            }
        }

        walk(index: 0, path: [])
        return results
    }

    static func googleFlightsURL(for leg: FlightPathLeg) -> URL? {
        let query = "Flights \(leg.from.iata) to \(leg.to.iata) on \(format(leg.date))"
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        return URL(string: "https://www.google.com/travel/flights?q=\(encoded)")
    }

    static func clampedInt(_ value: String, fallback: Int, min: Int, max: Int) -> Int {
        guard let parsed = Int(value.trimmingCharacters(in: .whitespacesAndNewlines)) else { return fallback }
        return Swift.min(Swift.max(parsed, min), max)
    }

    private static func permutations<T>(_ items: [T], limit: Int) -> [[T]] {
        var results: [[T]] = []
        var usedIndexes = Set<Int>()

        func walk(_ path: [T]) {
            guard results.count < limit else { return }
            if path.count == items.count {
                results.append(path)
                return
            }

            for index in items.indices where !usedIndexes.contains(index) {
                usedIndexes.insert(index)
                walk(path + [items[index]])
                usedIndexes.remove(index)
            }
        }

        walk([])
        return results
    }

    private static func nightCombinations(_ stops: [FlightPathResolvedStop], limit: Int) -> [[Int]] {
        var results: [[Int]] = []

        func walk(index: Int, path: [Int]) {
            guard results.count < limit else { return }
            guard index < stops.count else {
                results.append(path)
                return
            }

            let stop = stops[index]
            for nights in stop.minNights...stop.maxNights {
                walk(index: index + 1, path: path + [nights])
            }
        }

        walk(index: 0, path: [])
        return results
    }

    private static func distanceKm(from origin: FlightPathAirport, to destination: FlightPathAirport) -> Int {
        let radiusKm = 6371.0
        let deltaLatitude = degreesToRadians(destination.latitude - origin.latitude)
        let deltaLongitude = degreesToRadians(destination.longitude - origin.longitude)
        let originLatitude = degreesToRadians(origin.latitude)
        let destinationLatitude = degreesToRadians(destination.latitude)
        let a = sin(deltaLatitude / 2) * sin(deltaLatitude / 2)
            + cos(originLatitude) * cos(destinationLatitude)
            * sin(deltaLongitude / 2) * sin(deltaLongitude / 2)
        return Int((radiusKm * 2 * atan2(sqrt(a), sqrt(1 - a))).rounded())
    }

    private static func degreesToRadians(_ degrees: Double) -> Double {
        degrees * .pi / 180
    }
}

private struct FlightPathToolView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var originQuery = ""
    @State private var startDate = "2026-09-01"
    @State private var isStartCalendarOpen = false
    @State private var targetDays = "12"
    @State private var dayFlex = "2"
    @State private var startFlex = "3"
    @State private var returnHome = true
    @State private var isSearchingPrices = false
    @State private var searchError: String?
    @State private var pricedPaths: [FlightPathPricedPath] = []
    @State private var selectedPricedPathID: String?
    @State private var expandedFixedDateStopIDs: Set<UUID> = []
    @State private var airportSuggestionsByStopID: [UUID: [FlightPathAirportSuggestion]] = [:]
    @State private var stops: [FlightPathStopDraft] = [
        FlightPathStopDraft(query: "", minNights: "2", maxNights: "4", fixedDate: "")
    ]

    private var originAirport: FlightPathAirport? {
        FlightPathPlanner.airport(matching: originQuery)
    }

    private var resolvedStops: [FlightPathResolvedStop] {
        FlightPathPlanner.resolvedStops(from: stops)
    }

    private var candidates: [FlightPathCandidate] {
        FlightPathPlanner.candidates(
            origin: originAirport,
            stops: resolvedStops,
            startDate: FlightPathPlanner.parseDate(startDate),
            targetDays: FlightPathPlanner.clampedInt(targetDays, fallback: 12, min: 2, max: 90),
            dayFlex: FlightPathPlanner.clampedInt(dayFlex, fallback: 2, min: 0, max: 30),
            startFlex: FlightPathPlanner.clampedInt(startFlex, fallback: 3, min: 0, max: 30),
            returnHome: returnHome
        )
    }

    var body: some View {
        ZStack {
            Theme.pageBackground("travel2")
                .ignoresSafeArea()

            VStack(spacing: 0) {
                Theme.titleBanner(String(localized: "flight_paths.title"))

                ScrollView {
                    VStack(spacing: 12) {
                        tripShapeCard
                        destinationCard
                        if shouldShowResultsCard {
                            resultsCard
                        }
                        Spacer(minLength: 30)
                    }
                    .padding(.horizontal, Theme.pageHorizontalInset)
                    .padding(.top, 10)
                    .padding(.bottom, 28)
                }
                .scrollContentBackground(.hidden)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .overlay(alignment: .topLeading) {
            Button {
                dismiss()
            } label: {
                ZStack {
                    Theme.chromeIconButtonBackground(size: 40)
                    Image(systemName: "chevron.left")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.black)
                }
            }
            .buttonStyle(.plain)
            .padding(.leading, Theme.pageHorizontalInset)
            .padding(.top, 12)
        }
        .onChange(of: originQuery) { _, _ in clearPricedResults() }
        .onChange(of: startDate) { _, _ in clearPricedResults() }
        .onChange(of: targetDays) { _, _ in clearPricedResults() }
        .onChange(of: dayFlex) { _, _ in clearPricedResults() }
        .onChange(of: startFlex) { _, _ in clearPricedResults() }
        .onChange(of: returnHome) { _, _ in clearPricedResults() }
        .onChange(of: stops) { _, _ in clearPricedResults() }
    }

    private var introCard: some View {
        flightSection {
            Text("flight_paths.subtitle")
                .font(.system(size: 18, weight: .black))
                .foregroundStyle(.black)

            HStack(spacing: 10) {
                statPill(label: String(localized: "flight_paths.stops.title"), value: "\(resolvedStops.count)")
                statPill(label: String(localized: "flight_paths.routes"), value: "\(candidates.count)")
                statPill(label: String(localized: "flight_paths.source"), value: "Duffel")
            }
        }
    }

    private var tripShapeCard: some View {
        flightSection {
            HStack(alignment: .center, spacing: 10) {
                compactSectionHeader(String(localized: "flight_paths.search.title"), detail: "")
                Spacer(minLength: 0)
                Button {
                    returnHome.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: returnHome ? "arrow.2.circlepath" : "arrow.right")
                            .font(.system(size: 10, weight: .black))
                        Text(returnHome ? String(localized: "flight_paths.return") : String(localized: "flight_paths.one_way"))
                            .font(.system(size: 11, weight: .black))
                    }
                    .foregroundStyle(returnHome ? flightGreen : flightMuted)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(returnModeBadgeBackground(isActive: returnHome))
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 8) {
                inputField(
                    String(localized: "flight_paths.field.origin"),
                    text: $originQuery,
                    placeholder: String(localized: "flight_paths.field.airport_or_city_placeholder")
                )
                startDateField
            }

            if isStartCalendarOpen {
                startCalendar
            }

            HStack(spacing: 8) {
                inputField(String(localized: "flight_paths.field.days"), text: $targetDays, placeholder: "12", keyboard: .numberPad)
                inputField(String(localized: "flight_paths.field.date_flex"), text: $startFlex, placeholder: "3", keyboard: .numberPad)
                inputField(String(localized: "flight_paths.field.trip_flex"), text: $dayFlex, placeholder: "2", keyboard: .numberPad)
            }
        }
    }

    private var startDateField: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("flight_paths.field.start")
                .font(.system(size: 10, weight: .black))
                .tracking(0.25)
                .foregroundStyle(flightMuted.opacity(0.86))

            Button {
                withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                    isStartCalendarOpen.toggle()
                }
            } label: {
                HStack(spacing: 7) {
                    Text(startDate)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(flightInk)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                    Spacer(minLength: 0)
                    Image(systemName: "calendar")
                        .font(.system(size: 12, weight: .black))
                        .foregroundStyle(isStartCalendarOpen ? flightAccent : flightMuted)
                }
                .padding(.horizontal, 11)
                .frame(minHeight: 40)
                .background(inputBackground)
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var startCalendar: some View {
        DatePicker(String(localized: "flight_paths.field.start_date"), selection: startDateBinding, displayedComponents: .date)
            .datePickerStyle(.graphical)
            .labelsHidden()
            .tint(flightAccent)
            .padding(8)
            .background(startCalendarBackground)
    }

    private var startDateBinding: Binding<Date> {
        Binding(
            get: {
                FlightPathPlanner.parseDate(startDate) ?? Date()
            },
            set: { newValue in
                startDate = FlightPathPlanner.format(newValue)
            }
        )
    }

    private var destinationCard: some View {
        flightSection {
            HStack {
                compactSectionHeader(String(localized: "flight_paths.stops.title"), detail: draftRoutePreview)
                Spacer()
                Button {
                    guard stops.count < 5 else { return }
                    stops.append(FlightPathStopDraft(query: "", minNights: "2", maxNights: "4", fixedDate: ""))
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 15, weight: .black))
                        .foregroundStyle(flightInk)
                        .frame(width: 34, height: 34)
                        .background(iconButtonBackground)
                }
                .buttonStyle(.plain)
            }

            ForEach($stops) { $stop in
                stopEditor(stop: $stop)
            }

            Button {
                Task { await searchLivePrices() }
            } label: {
                HStack {
                    if isSearchingPrices {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 15, weight: .black))
                    }
                    Text(isSearchingPrices ? String(localized: "flight_paths.searching_live_prices") : String(localized: "flight_paths.find_cheapest_path"))
                        .font(.system(size: 14, weight: .black))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background(
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .fill(canSearchPrices ? flightInk : Color.black.opacity(0.26))
                )
            }
            .disabled(!canSearchPrices || isSearchingPrices)
            .buttonStyle(.plain)
        }
    }

    private var resultsCard: some View {
        flightSection {
            compactSectionHeader(
                String(localized: "flight_paths.results.cheapest_paths"),
                detail: pricedPaths.isEmpty ? "" : String(localized: "flight_paths.results.top_three")
            )

            if let searchError {
                Text(searchError)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.red.opacity(0.78))
                    .padding(12)
                    .background(errorBackground)
            } else {
                VStack(spacing: 7) {
                    ForEach(Array(pricedPaths.prefix(3).enumerated()), id: \.element.id) { index, pricedPath in
                        pathOptionRow(
                            pricedPath,
                            index: index,
                            isSelected: selectedPricedPathID == pricedPath.id
                        )
                    }
                }

                if let selectedPath = selectedPricedPath {
                    selectedPathDetailsCard(selectedPath)
                }
            }
        }
    }

    private var selectedPricedPath: FlightPathPricedPath? {
        let visiblePaths = Array(pricedPaths.prefix(3))
        return visiblePaths.first { $0.id == selectedPricedPathID } ?? visiblePaths.first
    }

    private var shouldShowResultsCard: Bool {
        !pricedPaths.isEmpty || searchError != nil
    }

    private var isSearchInputIncomplete: Bool {
        originAirport == nil
            || resolvedStops.count < 2
            || FlightPathPlanner.parseDate(startDate) == nil
    }

    private var canSearchPrices: Bool {
        !isSearchInputIncomplete
            && !candidates.isEmpty
    }

    private var draftRoutePreview: String {
        var cityNames: [String] = []
        if let originAirport {
            cityNames.append(originAirport.cityName)
        } else if !originQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            cityNames.append(originQuery.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        let stopCityNames = stops.compactMap { stop -> String? in
            let query = stop.query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else { return nil }
            if !stop.selectedAirports.isEmpty {
                return query
            }
            let options = FlightPathPlanner.airportDisplayOptions(for: stop)
            return options.first?.cityName ?? FlightPathPlanner.airport(matching: query)?.cityName ?? query
        }

        cityNames.append(contentsOf: stopCityNames)

        if returnHome, let first = cityNames.first, cityNames.count > 1 {
            cityNames.append(first)
        }

        return cityNames.isEmpty ? String(localized: "flight_paths.stops.add_cities") : cityNames.joined(separator: routeArrow)
    }

    @MainActor
    private func searchLivePrices() async {
        guard canSearchPrices else { return }

        isSearchingPrices = true
        searchError = nil

        do {
            pricedPaths = try await FlightPathPricingService.search(paths: Array(candidates.prefix(6)))
            selectedPricedPathID = pricedPaths.first?.id
        } catch {
            pricedPaths = []
            selectedPricedPathID = nil
            searchError = error.localizedDescription
        }

        isSearchingPrices = false
    }

    @MainActor
    private func clearPricedResults() {
        guard !isSearchingPrices else { return }
        pricedPaths = []
        selectedPricedPathID = nil
        searchError = nil
    }

    @MainActor
    private func fetchAirportSuggestions(for stopID: UUID, query: String) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else {
            airportSuggestionsByStopID[stopID] = []
            return
        }

        do {
            let suggestions = try await FlightPathAirportLookupService.search(query: trimmed)
            guard stops.contains(where: { $0.id == stopID && $0.query == query }) else { return }
            airportSuggestionsByStopID[stopID] = suggestions
        } catch {
            airportSuggestionsByStopID[stopID] = []
        }
    }

    private func stopEditor(stop: Binding<FlightPathStopDraft>) -> some View {
        let queryBinding = Binding<String>(
            get: { stop.wrappedValue.query },
            set: { newValue in
                if newValue != stop.wrappedValue.query {
                    stop.wrappedValue.query = newValue
                    stop.wrappedValue.selectedAirportIATAs = []
                    stop.wrappedValue.selectedAirports = []
                    Task { await fetchAirportSuggestions(for: stop.wrappedValue.id, query: newValue) }
                }
            }
        )
        let airportDisplayOptions = FlightPathPlanner.airportDisplayOptions(for: stop.wrappedValue)
        let suggestions = stop.wrappedValue.selectedAirportIATAs.isEmpty
            ? (airportSuggestionsByStopID[stop.wrappedValue.id] ?? [])
            : []
        let isFixedDateOpen = !stop.wrappedValue.fixedDate.isEmpty || expandedFixedDateStopIDs.contains(stop.wrappedValue.id)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("\(stopNumber(for: stop.wrappedValue.id))")
                    .font(.system(size: 11, weight: .black))
                    .foregroundStyle(flightAccent)
                    .frame(width: 26, height: 42)
                    .background(stopNumberBackground)

                inputField(
                    stopInputLabel(for: stop.wrappedValue, airportOptions: airportDisplayOptions),
                    text: queryBinding,
                    placeholder: String(localized: "flight_paths.field.airport_or_city_placeholder")
                )

                if stops.count > 2 {
                    Button {
                        expandedFixedDateStopIDs.remove(stop.wrappedValue.id)
                        airportSuggestionsByStopID.removeValue(forKey: stop.wrappedValue.id)
                        stops.removeAll { $0.id == stop.wrappedValue.id }
                    } label: {
                        Image(systemName: "minus")
                            .font(.system(size: 12, weight: .black))
                            .foregroundStyle(flightCoral)
                            .frame(width: 30, height: 42)
                            .background(removeButtonBackground)
                    }
                    .buttonStyle(.plain)
                }
            }

            if !suggestions.isEmpty {
                VStack(spacing: 5) {
                    ForEach(Array(suggestions.prefix(2))) { suggestion in
                        Button {
                            stop.wrappedValue.query = suggestion.cityName
                            stop.wrappedValue.selectedAirportIATAs = Set(suggestion.airports.map(\.iata))
                            stop.wrappedValue.selectedAirports = suggestion.airports
                            airportSuggestionsByStopID[stop.wrappedValue.id] = []
                        } label: {
                            airportSuggestionRow(suggestion)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if airportDisplayOptions.count > 1 || !stop.wrappedValue.selectedAirportIATAs.isEmpty {
                airportSelectionChips(airports: airportDisplayOptions, stop: stop)
            }

            HStack(spacing: 8) {
                compactInputField(String(localized: "flight_paths.field.min"), text: stop.minNights, placeholder: "2", keyboard: .numberPad)
                compactInputField(String(localized: "flight_paths.field.max"), text: stop.maxNights, placeholder: "4", keyboard: .numberPad)

                Button {
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                        if isFixedDateOpen && stop.wrappedValue.fixedDate.isEmpty {
                            _ = expandedFixedDateStopIDs.remove(stop.wrappedValue.id)
                        } else {
                            _ = expandedFixedDateStopIDs.insert(stop.wrappedValue.id)
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "calendar")
                            .font(.system(size: 10, weight: .black))
                        Text(stop.wrappedValue.fixedDate.isEmpty ? String(localized: "flight_paths.field.any_date") : stop.wrappedValue.fixedDate)
                            .font(.system(size: 11, weight: .black))
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    .foregroundStyle(isFixedDateOpen ? flightAccent : flightMuted)
                    .frame(maxWidth: .infinity)
                    .frame(height: 34)
                    .background(fixedDateButtonBackground(isActive: isFixedDateOpen))
                }
                .buttonStyle(.plain)
            }

            if isFixedDateOpen {
                HStack(spacing: 8) {
                    compactInputField(
                        String(localized: "flight_paths.field.must_be_there"),
                        text: stop.fixedDate,
                        placeholder: String(localized: "flight_paths.field.date_placeholder")
                    )
                    Button {
                        stop.wrappedValue.fixedDate = ""
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                            _ = expandedFixedDateStopIDs.remove(stop.wrappedValue.id)
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .black))
                            .foregroundStyle(flightMuted)
                            .frame(width: 34, height: 34)
                            .background(iconButtonBackground)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(10)
        .background(stopEditorBackground)
    }

    private func stopInputLabel(for draft: FlightPathStopDraft, airportOptions: [FlightPathAirport]) -> String {
        let query = draft.query.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !query.isEmpty, airportOptions.count == 1, let airport = airportOptions.first else {
            return String(localized: "flight_paths.field.city")
        }

        if airport.iata == query || airport.cityName.uppercased() == query {
            return airport.cityName
        }

        return String(localized: "flight_paths.field.city")
    }

    private func airportSuggestionRow(_ suggestion: FlightPathAirportSuggestion) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(suggestion.countryCode.map { "\(suggestion.cityName), \($0)" } ?? suggestion.cityName)
                    .font(.system(size: 12, weight: .black))
                    .foregroundStyle(flightInk)
                Text(suggestion.airports.map(\.iata).joined(separator: ", "))
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(flightMuted)
                    .lineLimit(1)
            }
            Spacer()
            Text("flight_paths.airports.all")
                .font(.system(size: 10, weight: .black))
                .foregroundStyle(flightGreen)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(bestBadgeBackground)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(suggestionBackground)
    }

    private func airportSelectionChips(airports: [FlightPathAirport], stop: Binding<FlightPathStopDraft>) -> some View {
        let selectedCodes = stop.wrappedValue.selectedAirportIATAs.isEmpty
            ? Set(airports.map(\.iata))
            : stop.wrappedValue.selectedAirportIATAs
        let orderedAirports = airports.enumerated().sorted { lhs, rhs in
            let lhsSelected = selectedCodes.contains(lhs.element.iata)
            let rhsSelected = selectedCodes.contains(rhs.element.iata)
            if lhsSelected != rhsSelected { return lhsSelected && !rhsSelected }
            return lhs.offset < rhs.offset
        }.map(\.element)

        return HStack(spacing: 6) {
            ForEach(orderedAirports) { airport in
                let isSelected = selectedCodes.contains(airport.iata)
                Button {
                    var next = selectedCodes
                    if next.contains(airport.iata), next.count > 1 {
                        next.remove(airport.iata)
                    } else {
                        next.insert(airport.iata)
                    }
                    stop.wrappedValue.selectedAirportIATAs = next
                } label: {
                    Text(airport.iata)
                        .font(.system(size: 10, weight: .black))
                        .foregroundStyle(isSelected ? flightAccent : flightMuted.opacity(0.58))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(airportChipBackground(isSelected: isSelected))
                        .opacity(isSelected ? 1 : 0.52)
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
    }

    private func pathOptionRow(_ pricedPath: FlightPathPricedPath, index: Int, isSelected: Bool) -> some View {
        let candidate = candidates.first { $0.id == pricedPath.id }
        let isBest = index == 0
        let routeCodes = pricedRouteCodes(pricedPath)

        return Button {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                selectedPricedPathID = pricedPath.id
            }
        } label: {
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .fill(isSelected ? (isBest ? flightGreen : flightAccent) : Color.black.opacity(0.12))
                    .frame(width: 4)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        if isBest {
                            Text("flight_paths.results.best")
                                .font(.system(size: 10, weight: .black))
                                .foregroundStyle(flightGreen)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(bestBadgeBackground)
                        } else {
                            Text("#\(index + 1)")
                                .font(.system(size: 11, weight: .black))
                                .foregroundStyle(flightAccent)
                        }

                        Text(routeCodeLine(routeCodes))
                            .font(.system(size: 13, weight: .black))
                            .foregroundStyle(flightInk)
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                    }
                    if let candidate {
                        Text(String(format: String(localized: "flight_paths.results.date_range_days_short_format"), locale: AppDisplayLocale.current, compactTripDateRangeText(candidate), candidate.tripDays))
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(flightMuted)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 6)

                VStack(alignment: .trailing, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(priceText(pricedPath.totalPrice, currency: pricedPath.currency))
                            .font(.system(size: 17, weight: .black))
                            .foregroundStyle(isBest ? flightGreen : flightInk)
                            .lineLimit(1)
                        Image(systemName: isSelected ? "chevron.up" : "chevron.down")
                            .font(.system(size: 9, weight: .black))
                            .foregroundStyle(flightMuted.opacity(0.72))
                    }
                }
            }
            .frame(minHeight: 50)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(pathOptionBackground(isSelected: isSelected, isBest: isBest))
        }
        .buttonStyle(.plain)
    }

    private func selectedPathDetailsCard(_ pricedPath: FlightPathPricedPath) -> some View {
        let candidate = candidates.first { $0.id == pricedPath.id }

        return VStack(alignment: .leading, spacing: 11) {
            tripRouteSummary(codes: pricedRouteCodes(pricedPath))

            if let candidate {
                VStack(spacing: 0) {
                    detailSectionHeader(String(localized: "flight_paths.details.stays"))
                    VStack(spacing: 0) {
                        ForEach(Array(candidate.stops.enumerated()), id: \.element.id) { index, item in
                            staySummaryRow(item)
                            if index < candidate.stops.count - 1 {
                                detailDivider
                            }
                        }
                    }
                    .background(detailListBackground)
                }
            }

            VStack(spacing: 0) {
                detailSectionHeader(String(localized: "flight_paths.details.flights"))
                VStack(spacing: 0) {
                    ForEach(Array(pricedPath.legs.enumerated()), id: \.element.id) { index, leg in
                        pricedLegRow(leg)
                        if index < pricedPath.legs.count - 1 {
                            detailDivider
                        }
                    }
                }
                .background(detailListBackground)
            }
        }
        .padding(12)
        .background(selectedDetailsBackground)
    }

    private func tripRouteSummary(codes: [String]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(routeCodeLine(codes))
                .font(.system(size: 16, weight: .black))
                .foregroundStyle(flightInk)
                .lineLimit(1)
                .minimumScaleFactor(0.74)
            Text(compactRouteCityLine(codes))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(flightMuted)
                .lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 2)
    }

    private func detailSectionHeader(_ title: String) -> some View {
        HStack {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .black))
                .tracking(0.8)
                .foregroundStyle(flightMuted.opacity(0.82))
            Spacer()
        }
        .padding(.bottom, 5)
    }

    private var detailDivider: some View {
        Rectangle()
            .fill(Color.black.opacity(0.055))
            .frame(height: 1)
            .padding(.leading, 10)
            .padding(.trailing, 10)
    }

    private func staySummaryRow(_ item: FlightPathCandidateStop) -> some View {
        HStack(alignment: .center, spacing: 9) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.stop.airport.cityName)
                    .font(.system(size: 13, weight: .black))
                    .foregroundStyle(flightInk)
                Text(stayDateRangeText(from: item.arrivalDate, to: item.departureDate))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(flightMuted)
            }

            Spacer()

            Text(String(format: String(localized: item.nights == 1 ? "flight_paths.details.night_count_singular" : "flight_paths.details.night_count_plural"), locale: AppDisplayLocale.current, item.nights))
                .font(.system(size: 11, weight: .black))
                .foregroundStyle(flightAccent)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(stayBadgeBackground)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.clear)
    }

    private func pricedLegRow(_ leg: FlightPathPricedLeg) -> some View {
        Button {
            if let deepLink = leg.deepLink, let url = URL(string: deepLink) {
                openURL(url)
            }
        } label: {
            HStack(alignment: .center, spacing: 9) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("\(leg.from)\(routeArrow)\(leg.to)")
                            .font(.system(size: 13, weight: .black))
                            .foregroundStyle(flightInk)
                            .lineLimit(1)
                        Text(isoDateText(leg.date))
                            .font(.system(size: 10, weight: .black))
                            .foregroundStyle(flightCoral)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(dateBadgeBackground)
                    }

                    Text(String(format: String(localized: "flight_paths.details.city_to_city_format"), locale: AppDisplayLocale.current, airportCityName(leg.from), airportCityName(leg.to)))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(flightMuted)
                        .lineLimit(1)

                    Text(leg.provider ?? "Duffel")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(flightMuted.opacity(0.78))
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 3) {
                    Text(priceText(leg.price, currency: leg.currency))
                        .font(.system(size: 14, weight: .black))
                        .foregroundStyle(flightInk)
                        .lineLimit(1)

                    if leg.deepLink != nil {
                        Image(systemName: "arrow.up.forward")
                            .font(.system(size: 10, weight: .black))
                            .foregroundStyle(flightMuted.opacity(0.62))
                    }
                }
            }
            .foregroundStyle(flightInk)
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .background(Color.clear)
        }
        .disabled(leg.deepLink == nil)
        .buttonStyle(.plain)
    }

    private func candidateCard(_ candidate: FlightPathCandidate, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(String(format: String(localized: "flight_paths.results.option_format"), locale: AppDisplayLocale.current, index + 1))
                        .font(.system(size: 16, weight: .black))
                        .foregroundStyle(.black)
                    Text(String(format: String(localized: "flight_paths.results.full_date_range_days_format"), locale: AppDisplayLocale.current, FlightPathPlanner.format(candidate.startDate), FlightPathPlanner.format(candidate.endDate), candidate.tripDays))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.black.opacity(0.65))
                }
                Spacer()
                Text("\(candidate.routeDistanceKm.formatted()) km")
                    .font(.system(size: 12, weight: .black))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(inputBackground)
            }

            Text(routeSummary(candidate))
                .font(.system(size: 14, weight: .black))
                .foregroundStyle(.black)

            ForEach(candidate.stops) { item in
                Text(String(format: String(localized: item.nights == 1 ? "flight_paths.results.stop_nights_singular_format" : "flight_paths.results.stop_nights_plural_format"), locale: AppDisplayLocale.current, item.stop.airport.cityName, FlightPathPlanner.format(item.arrivalDate), FlightPathPlanner.format(item.departureDate), item.nights))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.black.opacity(0.68))
            }

            ForEach(candidate.legs) { leg in
                Button {
                    if let url = FlightPathPlanner.googleFlightsURL(for: leg) {
                        openURL(url)
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "airplane")
                            .font(.system(size: 14, weight: .bold))
                        Text(String(format: String(localized: "flight_paths.results.leg_date_format"), locale: AppDisplayLocale.current, leg.from.iata, leg.to.iata, FlightPathPlanner.format(leg.date)))
                            .font(.system(size: 13, weight: .bold))
                        Spacer()
                    }
                    .foregroundStyle(.black)
                    .padding(12)
                    .background(inputBackground)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(15)
        .background(inputBackground)
    }

    private func routeSummary(_ candidate: FlightPathCandidate) -> String {
        let first = candidate.legs.first?.from.iata ?? ""
        let stops = candidate.stops.map { $0.stop.airport.iata }.joined(separator: routeArrow)
        let suffix = returnHome ? "\(routeArrow)\(candidate.legs.last?.to.iata ?? "")" : ""
        return "\(first)\(routeArrow)\(stops)\(suffix)"
    }

    private func pricedRouteSummary(_ path: FlightPathPricedPath) -> String {
        guard let first = path.legs.first else { return "" }
        let destinations = path.legs.map(\.to).joined(separator: routeArrow)
        return "\(first.from)\(routeArrow)\(destinations)"
    }

    private func pricedRouteCodes(_ path: FlightPathPricedPath) -> [String] {
        guard let first = path.legs.first else { return [] }
        return [first.from] + path.legs.map(\.to)
    }

    private func routeCityLine(_ codes: [String]) -> String {
        codes.map { airportCityName($0) }.joined(separator: routeArrow)
    }

    private func compactRouteCityLine(_ codes: [String]) -> String {
        codes.map { airportCityName($0) }.joined(separator: " • ")
    }

    private func routeCodeLine(_ codes: [String]) -> String {
        codes.joined(separator: routeArrow)
    }

    private var routeArrow: String { " → " }

    private func airportCityName(_ code: String) -> String {
        FlightPathPlanner.airport(matching: code)?.cityName ?? code
    }

    private func stopNumber(for id: UUID) -> Int {
        (stops.firstIndex { $0.id == id } ?? 0) + 1
    }

    private func tripDateRangeText(_ candidate: FlightPathCandidate) -> String {
        "\(shortDateText(candidate.startDate)) - \(fullDateText(candidate.endDate))"
    }

    private func compactTripDateRangeText(_ candidate: FlightPathCandidate) -> String {
        "\(shortDateText(candidate.startDate)) - \(shortDateText(candidate.endDate))"
    }

    private func stayDateRangeText(from arrivalDate: Date, to departureDate: Date) -> String {
        "\(shortDateText(arrivalDate)) - \(shortDateText(departureDate))"
    }

    private func isoDateText(_ value: String) -> String {
        guard let date = FlightPathPlanner.parseDate(value) else { return value }
        return shortDateText(date)
    }

    private func shortDateText(_ date: Date) -> String {
        AppDateFormatting.dateString(from: date, template: "MMMd")
    }

    private func fullDateText(_ date: Date) -> String {
        AppDateFormatting.dateString(from: date, dateStyle: .medium)
    }

    private func priceText(_ price: Double?, currency: String) -> String {
        guard let price else { return String(localized: "flight_paths.results.no_fare") }

        return AppCurrencyFormatter.string(amount: price, currencyCode: currency, minimumFractionDigits: 2)
    }

    private func sectionHeader(_ title: String, eyebrow: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(eyebrow.uppercased())
                .font(.system(size: 11, weight: .black))
                .tracking(0.6)
                .foregroundStyle(.black.opacity(0.58))
            Text(title)
                .font(.system(size: 18, weight: .black))
                .foregroundStyle(.black)
        }
    }

    private func compactSectionHeader(_ title: String, detail: String) -> some View {
        HStack(alignment: .lastTextBaseline, spacing: 8) {
            Text(title)
                .font(.system(size: 17, weight: .black))
                .foregroundStyle(flightInk)
            if !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(flightMuted.opacity(0.82))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
    }

    private func inputField(
        _ label: String,
        text: Binding<String>,
        placeholder: String,
        keyboard: UIKeyboardType = .default
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.system(size: 10, weight: .black))
                .tracking(0.25)
                .foregroundStyle(flightMuted.opacity(0.86))

            TextField(placeholder, text: text)
                .textInputAutocapitalization(.characters)
                .keyboardType(keyboard)
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(flightInk)
                .padding(.horizontal, 11)
                .frame(minHeight: 40)
                .background(inputBackground)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func compactInputField(
        _ label: String,
        text: Binding<String>,
        placeholder: String,
        keyboard: UIKeyboardType = .default
    ) -> some View {
        HStack(spacing: 7) {
            Text(label)
                .font(.system(size: 10, weight: .black))
                .foregroundStyle(flightMuted.opacity(0.86))
                .lineLimit(1)
            TextField(placeholder, text: text)
                .textInputAutocapitalization(.characters)
                .keyboardType(keyboard)
                .font(.system(size: 13, weight: .black))
                .foregroundStyle(flightInk)
                .multilineTextAlignment(.trailing)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity)
        .frame(height: 34)
        .background(inputBackground)
    }

    private func helperText(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.black.opacity(0.62))
    }

    private func statPill(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 11, weight: .black))
                .foregroundStyle(.black.opacity(0.58))
            Text(value)
                .font(.system(size: 16, weight: .black))
                .foregroundStyle(.black)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(inputBackground)
    }

    private func flightSection<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            content()
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color(red: 0.96, green: 0.93, blue: 0.87).opacity(0.90))
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .stroke(Color.white.opacity(0.38), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.10), radius: 12, y: 7)
        )
    }

    private var inputBackground: some View {
        RoundedRectangle(cornerRadius: 13, style: .continuous)
            .fill(Color.white.opacity(0.58))
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .stroke(Color.black.opacity(0.055), lineWidth: 1)
            )
    }

    private var startCalendarBackground: some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(Color.white.opacity(0.58))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(flightAccent.opacity(0.10), lineWidth: 1)
            )
    }

    private var modeToggleBackground: some View {
        RoundedRectangle(cornerRadius: 15, style: .continuous)
            .fill(Color.white.opacity(0.46))
            .overlay(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .stroke(Color.black.opacity(0.055), lineWidth: 1)
            )
    }

    private func routeModeIconBackground(isActive: Bool) -> some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(isActive ? flightGreen.opacity(0.10) : flightAccent.opacity(0.08))
    }

    private func returnModeBadgeBackground(isActive: Bool) -> some View {
        Capsule()
            .fill(isActive ? flightGreen.opacity(0.10) : Color.black.opacity(0.055))
            .overlay(
                Capsule()
                    .stroke(isActive ? flightGreen.opacity(0.16) : Color.black.opacity(0.06), lineWidth: 1)
            )
    }

    private var stopEditorBackground: some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(Color.white.opacity(0.43))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(Color.black.opacity(0.045), lineWidth: 1)
            )
    }

    private var stopNumberBackground: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(flightAccent.opacity(0.085))
    }

    private var iconButtonBackground: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color.white.opacity(0.54))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.black.opacity(0.055), lineWidth: 1)
            )
    }

    private var suggestionBackground: some View {
        RoundedRectangle(cornerRadius: 11, style: .continuous)
            .fill(flightAccent.opacity(0.065))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(flightAccent.opacity(0.10), lineWidth: 1)
            )
    }

    private func airportChipBackground(isSelected: Bool) -> some View {
        Capsule()
            .fill(isSelected ? flightAccent.opacity(0.10) : Color.white.opacity(0.42))
            .overlay(
                Capsule()
                    .stroke(isSelected ? flightAccent.opacity(0.16) : Color.black.opacity(0.045), lineWidth: 1)
            )
    }

    private func fixedDateButtonBackground(isActive: Bool) -> some View {
        RoundedRectangle(cornerRadius: 11, style: .continuous)
            .fill(isActive ? flightAccent.opacity(0.085) : Color.white.opacity(0.48))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(isActive ? flightAccent.opacity(0.15) : Color.black.opacity(0.045), lineWidth: 1)
            )
    }

    private var removeButtonBackground: some View {
        Circle()
            .fill(flightCoral.opacity(0.075))
    }

    private var noticeBackground: some View {
        RoundedRectangle(cornerRadius: 13, style: .continuous)
            .fill(flightGold.opacity(0.12))
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .stroke(flightGold.opacity(0.14), lineWidth: 1)
            )
    }

    private var errorBackground: some View {
        RoundedRectangle(cornerRadius: 13, style: .continuous)
            .fill(flightCoral.opacity(0.09))
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .stroke(flightCoral.opacity(0.13), lineWidth: 1)
            )
    }

    private var emptyStateBackground: some View {
        RoundedRectangle(cornerRadius: 13, style: .continuous)
            .fill(Color.white.opacity(0.48))
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .stroke(flightAccent.opacity(0.08), lineWidth: 1)
            )
    }

    private var flightInk: Color {
        Color(red: 0.10, green: 0.11, blue: 0.12)
    }

    private var flightMuted: Color {
        Color(red: 0.39, green: 0.38, blue: 0.36)
    }

    private var flightAccent: Color {
        Color(red: 0.10, green: 0.39, blue: 0.56)
    }

    private var flightGreen: Color {
        Color(red: 0.12, green: 0.47, blue: 0.33)
    }

    private var flightCoral: Color {
        Color(red: 0.78, green: 0.30, blue: 0.23)
    }

    private var flightGold: Color {
        Color(red: 0.74, green: 0.51, blue: 0.18)
    }

    private var resultCardBackground: some View {
        RoundedRectangle(cornerRadius: 22, style: .continuous)
            .fill(Color(red: 1.0, green: 0.985, blue: 0.945).opacity(0.94))
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .stroke(flightAccent.opacity(0.14), lineWidth: 1.2)
            )
    }

    private func pathOptionBackground(isSelected: Bool, isBest: Bool) -> some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(
                isSelected
                ? (isBest ? flightGreen.opacity(0.095) : flightAccent.opacity(0.075))
                : Color.white.opacity(0.50)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(
                        isSelected
                        ? (isBest ? flightGreen.opacity(0.22) : flightAccent.opacity(0.18))
                        : Color.black.opacity(0.045),
                        lineWidth: isSelected ? 1.3 : 1
                    )
            )
    }

    private var selectedDetailsBackground: some View {
        RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(Color.white.opacity(0.34))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(Color.black.opacity(0.045), lineWidth: 1)
            )
    }

    private var detailListBackground: some View {
        RoundedRectangle(cornerRadius: 13, style: .continuous)
            .fill(Color.white.opacity(0.48))
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .stroke(Color.black.opacity(0.045), lineWidth: 1)
            )
    }

    private var bestBadgeBackground: some View {
        Capsule()
            .fill(flightGreen.opacity(0.10))
            .overlay(
                Capsule()
                    .stroke(flightGreen.opacity(0.16), lineWidth: 1)
            )
    }

    private var stayBadgeBackground: some View {
        Capsule()
            .fill(flightAccent.opacity(0.08))
    }

    private var dateBadgeBackground: some View {
        Capsule()
            .fill(flightCoral.opacity(0.09))
    }

    private var pricePillBackground: some View {
        RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(flightGreen.opacity(0.10))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(flightGreen.opacity(0.18), lineWidth: 1)
            )
    }

    private var routePillBackground: some View {
        RoundedRectangle(cornerRadius: 13, style: .continuous)
            .fill(flightAccent.opacity(0.09))
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .stroke(flightAccent.opacity(0.16), lineWidth: 1)
            )
    }

    private var routeSummaryBackground: some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(flightAccent.opacity(0.075))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(flightAccent.opacity(0.13), lineWidth: 1)
            )
    }

    private var summaryRowBackground: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color.white.opacity(0.42))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.black.opacity(0.04), lineWidth: 1)
            )
    }

    private var legRowBackground: some View {
        RoundedRectangle(cornerRadius: 13, style: .continuous)
            .fill(Color.white.opacity(0.56))
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .stroke(flightAccent.opacity(0.09), lineWidth: 1)
            )
    }
}

private struct TripPlannerNavigationChrome<Trailing: View>: ViewModifier {
    @Environment(\.dismiss) private var dismiss

    let showsBackButton: Bool
    let trailing: Trailing

    init(
        showsBackButton: Bool,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.showsBackButton = showsBackButton
        self.trailing = trailing()
    }

    func body(content: Content) -> some View {
        content
            .toolbar(.hidden, for: .navigationBar)
            .overlay(alignment: .top) {
                HStack {
                    if showsBackButton {
                        Button {
                            dismiss()
                        } label: {
                            ZStack {
                                Theme.chromeIconButtonBackground(size: 40)
                                Image(systemName: "chevron.left")
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundStyle(.black)
                            }
                        }
                        .buttonStyle(.plain)
                    }

                    Spacer()

                    trailing
                }
                .padding(.horizontal, Theme.pageHorizontalInset)
                .padding(.top, 12)
            }
    }
}

private extension View {
    func tripPlannerNavigationChrome<Trailing: View>(
        showsBackButton: Bool = true,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        modifier(
            TripPlannerNavigationChrome(
                showsBackButton: showsBackButton,
                trailing: trailing
            )
        )
    }
}

private struct TripPlannerLazyDestination<Content: View>: View {
    let content: () -> Content

    init(@ViewBuilder content: @escaping () -> Content) {
        self.content = content
    }

    var body: some View {
        let _ = TripPlannerDebugLog.probe("TripPlannerLazyDestination.body")
        content()
    }
}

private struct TripPlannerDebugProbeView: View {
    init(_ name: String, _ detail: String = "") {
        TripPlannerDebugLog.probe(name, detail)
    }

    var body: some View {
        EmptyView()
    }
}

struct PlanningListActionButton: View {
    let kind: PlanningListKind
    let isActive: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(
                        isActive
                        ? kind.tint.opacity(0.90)
                        : Color.white.opacity(0.82)
                    )
                    .frame(width: 44, height: 44)
                    .overlay(
                        Circle()
                            .stroke(
                                isActive
                                ? kind.tint.opacity(0.95)
                                : Color.white.opacity(0.65),
                                lineWidth: 1.5
                            )
                    )
                    .shadow(color: .black.opacity(0.12), radius: 8, y: 4)

                if kind == .bucket {
                    Text("🪣")
                        .font(.system(size: 22))
                        .opacity(isActive ? 1.0 : 0.85)
                } else {
                    Image(systemName: isActive ? kind.filledIcon : kind.icon)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.black)
                }

                Circle()
                    .fill(Color.white.opacity(0.96))
                    .frame(width: 17, height: 17)
                    .overlay(
                        Image(systemName: isActive ? "checkmark" : "plus")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(isActive ? Color.green : Color.black.opacity(0.72))
                    )
                    .shadow(color: .black.opacity(0.10), radius: 3, y: 2)
                    .offset(x: 13, y: 13)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            isActive
            ? String(format: String(localized: "planning.country_toggle.remove_format"), locale: AppDisplayLocale.current, kind.shortTitle)
            : String(format: String(localized: "planning.country_toggle.add_format"), locale: AppDisplayLocale.current, kind.shortTitle)
        )
    }
}

struct PlanningCountryPickerView: View {
    let kind: PlanningListKind
    let countries: [Country]
    let selectedIds: Set<String>
    let otherSelectedIds: Set<String>
    let onSave: (Set<String>) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""
    @State private var sort: CountrySort = .name
    @State private var sortOrder: SortOrder = .ascending
    @State private var draftSelectedIds: Set<String>
    @State private var isSaving = false

    init(
        kind: PlanningListKind,
        countries: [Country],
        selectedIds: Set<String>,
        otherSelectedIds: Set<String>,
        onSave: @escaping (Set<String>) -> Void
    ) {
        self.kind = kind
        self.countries = countries
        self.selectedIds = selectedIds
        self.otherSelectedIds = otherSelectedIds
        self.onSave = onSave
        _draftSelectedIds = State(initialValue: selectedIds)
    }

    private var hasChanges: Bool {
        draftSelectedIds != selectedIds
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 12) {
                Button {
                    dismiss()
                } label: {
                    ZStack {
                        Theme.chromeIconButtonBackground(size: 44)
                        Image(systemName: "xmark")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.black)
                    }
                }
                .buttonStyle(.plain)

                DiscoveryControlsView(
                    sort: $sort,
                    sortOrder: $sortOrder
                )
                .frame(maxWidth: .infinity)

                Button {
                    isSaving = true
                    onSave(draftSelectedIds)
                    dismiss()
                } label: {
                    Text(isSaving ? String(localized: "common.saving") : String(localized: "common.save"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(
                            Capsule()
                                .fill(hasChanges ? Theme.accent : Color.gray.opacity(0.55))
                        )
                }
                .buttonStyle(.plain)
                .disabled(!hasChanges || isSaving)
                .opacity(hasChanges ? 1 : 0.5)
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)

            VStack(spacing: 4) {
                Text(kind.pickerTitle)
                    .font(.headline)
                    .foregroundStyle(.black)

                Text(kind.pickerSubtitle)
                    .font(.footnote)
                    .foregroundStyle(.black.opacity(0.66))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
            }
            .padding(.top, 4)

            CountryListView(
                showsSearchBar: true,
                searchText: $searchText,
                countries: countries,
                sort: $sort,
                sortOrder: $sortOrder,
                mode: .picker(
                    kind: kind,
                    selectedIds: draftSelectedIds,
                    otherSelectedIds: otherSelectedIds,
                    onSelect: { country in
                        if draftSelectedIds.contains(country.id) {
                            draftSelectedIds.remove(country.id)
                        } else {
                            draftSelectedIds.insert(country.id)
                        }
                    }
                )
            )
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(
            Theme.pageBackground("travel1")
                .ignoresSafeArea()
        )
        .toolbar(.hidden, for: .navigationBar)
    }
}

struct TripPlannerFriendSnapshot: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    let displayName: String
    let username: String
    let avatarURL: String?

    init(
        id: UUID,
        displayName: String,
        username: String,
        avatarURL: String?
    ) {
        self.id = id
        self.displayName = Self.normalizedTripDisplayName(displayName, username: username)
        self.username = username
        self.avatarURL = avatarURL
    }

    enum CodingKeys: String, CodingKey {
        case id
        case displayName
        case username
        case avatarURL
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        let rawDisplayName = try container.decodeIfPresent(String.self, forKey: .displayName) ?? ""
        username = try container.decode(String.self, forKey: .username)
        avatarURL = try container.decodeIfPresent(String.self, forKey: .avatarURL)
        displayName = Self.normalizedTripDisplayName(rawDisplayName, username: username)
    }

    private static func normalizedTripDisplayName(_ rawDisplayName: String, username: String) -> String {
        let trimmed = rawDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.contains(",") {
            let commaSeparatedParts = trimmed
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }

            if commaSeparatedParts.count >= 2 {
                let preferred = commaSeparatedParts[1]
                if let firstWord = preferred.split(whereSeparator: \.isWhitespace).first {
                    return String(firstWord)
                }
            }
        }

        if let firstWord = trimmed.split(whereSeparator: \.isWhitespace).first, !firstWord.isEmpty {
            return String(firstWord)
        }

        let trimmedUsername = username.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedUsername.isEmpty ? "Traveler" : trimmedUsername
    }

    static func currentUserFallback(userId: UUID) -> TripPlannerFriendSnapshot {
        return TripPlannerFriendSnapshot(
            id: userId,
            displayName: String(localized: "trip_planner.you"),
            username: "traveler",
            avatarURL: nil
        )
    }

    static func currentAuthUserSnapshot(userId: UUID) -> TripPlannerFriendSnapshot? {
        guard let user = SupabaseManager.shared.client.auth.currentUser,
              user.id == userId else {
            return nil
        }

        let metadata = user.userMetadata
        let firstName =
            metadata["first_name"]?.stringValue?.plannerTrimmedNilIfEmpty ??
            metadata["given_name"]?.stringValue?.plannerTrimmedNilIfEmpty
        let fullName =
            metadata["full_name"]?.stringValue?.plannerTrimmedNilIfEmpty ??
            metadata["name"]?.stringValue?.plannerTrimmedNilIfEmpty
        let username =
            metadata["user_name"]?.stringValue?.plannerTrimmedNilIfEmpty ??
            metadata["preferred_username"]?.stringValue?.plannerTrimmedNilIfEmpty ??
            "traveler"
        let avatarURL =
            metadata["avatar_url"]?.stringValue?.plannerTrimmedNilIfEmpty ??
            metadata["picture"]?.stringValue?.plannerTrimmedNilIfEmpty

        let displayName = [firstName, fullName]
            .compactMap { $0 }
            .first ?? String(localized: "trip_planner.you")

        return TripPlannerFriendSnapshot(
            id: userId,
            displayName: displayName,
            username: username,
            avatarURL: avatarURL
        )
    }
}

enum TripPlannerAvailabilityKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case exactDates
    case flexibleMonth

    var id: String { rawValue }

    var title: String {
        switch self {
        case .exactDates:
            return String(localized: "trip_planner.availability.kind.exact_dates")
        case .flexibleMonth:
            return String(localized: "trip_planner.availability.kind.flexible_month")
        }
    }

    var subtitle: String {
        switch self {
        case .exactDates:
            return String(localized: "trip_planner.availability.kind.exact_dates_subtitle")
        case .flexibleMonth:
            return String(localized: "trip_planner.availability.kind.flexible_month_subtitle")
        }
    }
}

struct TripPlannerAvailabilityProposal: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    let participantId: String
    let participantName: String
    let participantUsername: String?
    let participantAvatarURL: String?
    let kind: TripPlannerAvailabilityKind
    let startDate: Date
    let endDate: Date

    init(
        id: UUID = UUID(),
        participantId: String,
        participantName: String,
        participantUsername: String?,
        participantAvatarURL: String?,
        kind: TripPlannerAvailabilityKind,
        startDate: Date,
        endDate: Date
    ) {
        self.id = id
        self.participantId = participantId
        self.participantName = participantName
        self.participantUsername = participantUsername
        self.participantAvatarURL = participantAvatarURL
        self.kind = kind
        self.startDate = startDate
        self.endDate = endDate
    }

    enum CodingKeys: String, CodingKey {
        case id
        case participantId
        case participantName
        case participantUsername
        case participantAvatarURL
        case kind
        case startDate
        case endDate
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        participantId = try container.decode(String.self, forKey: .participantId)
        participantName = try container.decode(String.self, forKey: .participantName)
        participantUsername = try container.decodeIfPresent(String.self, forKey: .participantUsername)
        participantAvatarURL = try container.decodeIfPresent(String.self, forKey: .participantAvatarURL)
        kind = try container.decode(TripPlannerAvailabilityKind.self, forKey: .kind)
        startDate = try container.decodeFlexibleDate(forKey: .startDate)
        endDate = try container.decodeFlexibleDate(forKey: .endDate)
    }
}

enum TripPlannerDayPlanKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case country
    case travel

    var id: String { rawValue }

    var title: String {
        switch self {
        case .country: return String(localized: "trip_planner.itinerary.country")
        case .travel: return String(localized: "trip_planner.itinerary.travel")
        }
    }
}

enum TripPlannerChecklistCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    case accommodation
    case attractionTickets
    case transportBooking
    case reservation
    case visa
    case insurance
    case packing
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .accommodation: return String(localized: "trip_planner.checklist.category.accommodation")
        case .attractionTickets: return String(localized: "trip_planner.checklist.category.attraction_tickets")
        case .transportBooking: return String(localized: "trip_planner.checklist.category.transport_booking")
        case .reservation: return String(localized: "trip_planner.checklist.category.reservation")
        case .visa: return String(localized: "trip_planner.checklist.category.visa")
        case .insurance: return String(localized: "trip_planner.checklist.category.insurance")
        case .packing: return String(localized: "trip_planner.checklist.category.packing")
        case .custom: return String(localized: "trip_planner.checklist.category.custom")
        }
    }

    var symbolName: String {
        switch self {
        case .accommodation: return "bed.double.fill"
        case .attractionTickets: return "ticket.fill"
        case .transportBooking: return "tram.fill"
        case .reservation: return "fork.knife"
        case .visa: return "globe"
        case .insurance: return "cross.case.fill"
        case .packing: return "suitcase.rolling.fill"
        case .custom: return "checklist"
        }
    }
}

/// Exact input captured when a checklist cost is entered, in addition to
/// its normalized USD ledger value. Optional for backward compatibility.
struct TripPlannerChecklistReceipt: Codable, Hashable, Sendable {
    let currencyCode: String
    let amount: Double
    let usdPerUnit: Double
    let rateSource: String
}

struct TripPlannerChecklistItem: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    let category: TripPlannerChecklistCategory
    let title: String
    let notes: String
    let expenseSourceItemId: UUID?
    let linkedExpenseId: UUID?
    let linkedExpenseAmount: Double?
    let linkedExpenseCurrencyCode: String?
    let linkedExpenseReceipt: TripPlannerChecklistReceipt?
    let linkedExpenseDate: Date?
    let isCompleted: Bool
    let completedById: String?
    let completedByName: String?
    let completedAt: Date?

    init(
        id: UUID = UUID(),
        category: TripPlannerChecklistCategory,
        title: String,
        notes: String = "",
        expenseSourceItemId: UUID? = nil,
        linkedExpenseId: UUID? = nil,
        linkedExpenseAmount: Double? = nil,
        linkedExpenseCurrencyCode: String? = nil,
        linkedExpenseReceipt: TripPlannerChecklistReceipt? = nil,
        linkedExpenseDate: Date? = nil,
        isCompleted: Bool = false,
        completedById: String? = nil,
        completedByName: String? = nil,
        completedAt: Date? = nil
    ) {
        self.id = id
        self.category = category
        self.title = title
        self.notes = notes
        self.expenseSourceItemId = expenseSourceItemId
        self.linkedExpenseId = linkedExpenseId
        self.linkedExpenseAmount = linkedExpenseAmount
        self.linkedExpenseCurrencyCode = AppCurrencyCatalog.normalizedCode(linkedExpenseCurrencyCode)
        self.linkedExpenseReceipt = linkedExpenseReceipt
        self.linkedExpenseDate = linkedExpenseDate
        self.isCompleted = isCompleted
        self.completedById = completedById
        self.completedByName = completedByName
        self.completedAt = completedAt
    }

    enum CodingKeys: String, CodingKey {
        case id
        case category
        case title
        case notes
        case expenseSourceItemId
        case linkedExpenseId
        case linkedExpenseAmount
        case linkedExpenseCurrencyCode
        case linkedExpenseReceipt
        case linkedExpenseDate
        case isCompleted
        case completedById
        case completedByName
        case completedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        category = try container.decodeIfPresent(TripPlannerChecklistCategory.self, forKey: .category) ?? .custom
        title = try container.decode(String.self, forKey: .title)
        notes = try container.decodeIfPresent(String.self, forKey: .notes) ?? ""
        expenseSourceItemId = try container.decodeIfPresent(UUID.self, forKey: .expenseSourceItemId)
        linkedExpenseId = try container.decodeIfPresent(UUID.self, forKey: .linkedExpenseId)
        linkedExpenseAmount = try container.decodeIfPresent(Double.self, forKey: .linkedExpenseAmount)
        linkedExpenseCurrencyCode = AppCurrencyCatalog.normalizedCode(
            try container.decodeIfPresent(String.self, forKey: .linkedExpenseCurrencyCode)
        )
        linkedExpenseReceipt = try container.decodeIfPresent(TripPlannerChecklistReceipt.self, forKey: .linkedExpenseReceipt)
        linkedExpenseDate = try container.decodeFlexibleDateIfPresent(forKey: .linkedExpenseDate)
        isCompleted = try container.decodeIfPresent(Bool.self, forKey: .isCompleted) ?? false
        completedById = try container.decodeIfPresent(String.self, forKey: .completedById)
        completedByName = try container.decodeIfPresent(String.self, forKey: .completedByName)
        completedAt = try container.decodeFlexibleDateIfPresent(forKey: .completedAt)
    }

    func updatedCompletion(
        isCompleted: Bool,
        actorId: UUID?,
        actorName: String
    ) -> TripPlannerChecklistItem {
        TripPlannerChecklistItem(
            id: id,
            category: category,
            title: title,
            notes: notes,
            expenseSourceItemId: expenseSourceItemId,
            linkedExpenseId: linkedExpenseId,
            linkedExpenseAmount: linkedExpenseAmount,
            linkedExpenseCurrencyCode: linkedExpenseCurrencyCode,
            linkedExpenseReceipt: linkedExpenseReceipt,
            linkedExpenseDate: linkedExpenseDate,
            isCompleted: isCompleted,
            completedById: isCompleted ? actorId?.uuidString : nil,
            completedByName: isCompleted ? actorName : nil,
            completedAt: isCompleted ? Date() : nil
        )
    }

    func updatedNotes(_ notes: String) -> TripPlannerChecklistItem {
        TripPlannerChecklistItem(
            id: id,
            category: category,
            title: title,
            notes: notes,
            expenseSourceItemId: expenseSourceItemId,
            linkedExpenseId: linkedExpenseId,
            linkedExpenseAmount: linkedExpenseAmount,
            linkedExpenseCurrencyCode: linkedExpenseCurrencyCode,
            linkedExpenseReceipt: linkedExpenseReceipt,
            linkedExpenseDate: linkedExpenseDate,
            isCompleted: isCompleted,
            completedById: completedById,
            completedByName: completedByName,
            completedAt: completedAt
        )
    }

    func updatedTitle(_ title: String) -> TripPlannerChecklistItem {
        TripPlannerChecklistItem(
            id: id,
            category: category,
            title: title,
            notes: notes,
            expenseSourceItemId: expenseSourceItemId,
            linkedExpenseId: linkedExpenseId,
            linkedExpenseAmount: linkedExpenseAmount,
            linkedExpenseCurrencyCode: linkedExpenseCurrencyCode,
            linkedExpenseReceipt: linkedExpenseReceipt,
            linkedExpenseDate: linkedExpenseDate,
            isCompleted: isCompleted,
            completedById: completedById,
            completedByName: completedByName,
            completedAt: completedAt
        )
    }

    func updatedExpenseLink(
        expenseId: UUID?,
        amount: Double?,
        currencyCode: String?,
        date: Date?,
        receipt: TripPlannerChecklistReceipt? = nil
    ) -> TripPlannerChecklistItem {
        updatedExpenseSync(
            sourceItemId: expenseSourceItemId,
            expenseId: expenseId,
            amount: amount,
            currencyCode: currencyCode,
            date: date,
            receipt: receipt
        )
    }

    func updatedExpenseSync(
        sourceItemId: UUID?,
        expenseId: UUID?,
        amount: Double?,
        currencyCode: String?,
        date: Date?,
        receipt: TripPlannerChecklistReceipt? = nil
    ) -> TripPlannerChecklistItem {
        let preservedReceipt = amount != nil && amount == linkedExpenseAmount
            && currencyCode == linkedExpenseCurrencyCode ? linkedExpenseReceipt : nil
        return TripPlannerChecklistItem(
            id: id,
            category: category,
            title: title,
            notes: notes,
            expenseSourceItemId: sourceItemId,
            linkedExpenseId: expenseId,
            linkedExpenseAmount: amount,
            linkedExpenseCurrencyCode: currencyCode,
            linkedExpenseReceipt: amount == nil ? nil : (receipt ?? preservedReceipt),
            linkedExpenseDate: date,
            isCompleted: isCompleted,
            completedById: completedById,
            completedByName: completedByName,
            completedAt: completedAt
        )
    }

    var supportsExpenseTracking: Bool {
        switch category {
        case .visa, .packing:
            return false
        case .accommodation, .attractionTickets, .transportBooking, .reservation, .insurance, .custom:
            return true
        }
    }

    var expenseSyncKey: UUID {
        expenseSourceItemId ?? id
    }

    var hasLinkedExpenseDetails: Bool {
        linkedExpenseAmount != nil || linkedExpenseId != nil
    }

    func duplicatedForNewChecklistEntry() -> TripPlannerChecklistItem {
        TripPlannerChecklistItem(
            category: category,
            title: title,
            notes: notes,
            linkedExpenseCurrencyCode: linkedExpenseCurrencyCode,
            isCompleted: false,
            completedById: nil,
            completedByName: nil,
            completedAt: nil
        )
    }
}

struct TripPlannerPackingEntry: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    var title: String
    var note: String

    init(id: UUID = UUID(), title: String, note: String = "") {
        self.id = id
        self.title = title
        self.note = note
    }
}

struct TripPlannerPackingProgress: Codable, Identifiable, Hashable, Sendable {
    let userKey: String
    let userName: String
    let checkedEntryIDs: [UUID]

    var id: String { userKey }

    init(userKey: String, userName: String, checkedEntryIDs: [UUID] = []) {
        self.userKey = userKey
        self.userName = userName
        self.checkedEntryIDs = checkedEntryIDs
    }

    func updatedCheckedEntryIDs(_ ids: Set<UUID>) -> TripPlannerPackingProgress {
        TripPlannerPackingProgress(
            userKey: userKey,
            userName: userName,
            checkedEntryIDs: ids.sorted { $0.uuidString < $1.uuidString }
        )
    }
}

private enum TripPlannerPackingCodec {
    private static let fieldSeparator = "||"

    static func decodeEntries(from notes: String) -> [TripPlannerPackingEntry] {
        notes
            .split(whereSeparator: \.isNewline)
            .compactMap { rawLine in
                let raw = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !raw.isEmpty else { return nil }

                let parts = raw.components(separatedBy: fieldSeparator)

                if parts.count >= 3, let id = UUID(uuidString: parts[0]) {
                    let title = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !title.isEmpty else { return nil }
                    let note = parts.dropFirst(2).joined(separator: fieldSeparator)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    return TripPlannerPackingEntry(id: id, title: title, note: note)
                }

                let title = parts.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !title.isEmpty else { return nil }
                let note = parts.count > 1
                    ? parts.dropFirst().joined(separator: fieldSeparator).trimmingCharacters(in: .whitespacesAndNewlines)
                    : ""
                return TripPlannerPackingEntry(
                    id: stableLegacyID(for: raw),
                    title: title,
                    note: note
                )
            }
    }

    static func encodeEntries(_ entries: [TripPlannerPackingEntry]) -> String {
        entries
            .map { entry in
                [
                    entry.id.uuidString,
                    entry.title.trimmingCharacters(in: .whitespacesAndNewlines),
                    entry.note.trimmingCharacters(in: .whitespacesAndNewlines)
                ].joined(separator: fieldSeparator)
            }
            .joined(separator: "\n")
    }

    static func sanitizedProgressEntries(
        _ progressEntries: [TripPlannerPackingProgress],
        sharedEntries: [TripPlannerPackingEntry]
    ) -> [TripPlannerPackingProgress] {
        let validIDs = Set(sharedEntries.map(\.id))
        return progressEntries.map { progress in
            let keptIDs = Set(progress.checkedEntryIDs).intersection(validIDs)
            return progress.updatedCheckedEntryIDs(keptIDs)
        }
    }

    private static func stableLegacyID(for raw: String) -> UUID {
        let digest = Insecure.MD5.hash(data: Data(raw.utf8))
        let bytes = Array(digest)
        let uuidBytes: uuid_t = (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        )
        return UUID(uuid: uuidBytes)
    }
}

private enum TripPlannerChecklistTemplates {
    static var accommodationTitle: String { String(localized: "trip_planner.checklist.template.accommodation") }
    static var transportationTitle: String { String(localized: "trip_planner.checklist.template.transportation") }
    static var visaTitle: String { String(localized: "trip_planner.checklist.template.apply_for_visas") }
    static var packingTitle: String { String(localized: "trip_planner.checklist.template.what_to_pack") }
    static var packingSuggestions: [String] {
        [
            String(localized: "trip_planner.checklist.packing.passport"),
            String(localized: "trip_planner.checklist.packing.camera"),
            String(localized: "trip_planner.checklist.packing.phone_charger"),
            String(localized: "trip_planner.checklist.packing.travel_adapter"),
            String(localized: "trip_planner.checklist.packing.medication"),
            String(localized: "trip_planner.checklist.packing.comfortable_shoes"),
            String(localized: "trip_planner.checklist.packing.rain_layer"),
            String(localized: "trip_planner.checklist.packing.toiletries"),
            String(localized: "trip_planner.checklist.packing.earplugs"),
            String(localized: "trip_planner.checklist.packing.headphones"),
            String(localized: "trip_planner.checklist.packing.sunscreen"),
            String(localized: "trip_planner.checklist.packing.eye_mask"),
            String(localized: "trip_planner.checklist.packing.slippers")
        ]
    }

    static var daySuggestions: [TripPlannerChecklistItem] {
        [
            TripPlannerChecklistItem(category: .attractionTickets, title: String(localized: "trip_planner.checklist.suggestion.book_attraction_tickets")),
            TripPlannerChecklistItem(category: .transportBooking, title: String(localized: "trip_planner.checklist.suggestion.book_transport")),
            TripPlannerChecklistItem(category: .reservation, title: String(localized: "trip_planner.checklist.suggestion.reserve_restaurant"))
        ]
    }

    static func defaultAccommodationItem() -> TripPlannerChecklistItem {
        TripPlannerChecklistItem(category: .accommodation, title: accommodationTitle)
    }

    static func defaultTransportationItem() -> TripPlannerChecklistItem {
        TripPlannerChecklistItem(category: .transportBooking, title: transportationTitle)
    }

    static func defaultPackingItem(existing: TripPlannerChecklistItem? = nil) -> TripPlannerChecklistItem {
        TripPlannerChecklistItem(
            id: existing?.id ?? UUID(),
            category: .packing,
            title: packingTitle,
            notes: existing?.notes ?? "",
            isCompleted: false,
            completedById: nil,
            completedByName: nil,
            completedAt: nil
        )
    }
}

private struct TripPlannerRideApp: Identifiable, Hashable {
    let name: String
    let note: String
    let appStoreURL: URL?
    let appStoreLaunchURL: URL?
    let iconURL: URL?

    var id: String { name }
}

private struct TripPlannerCountryRideAppGuide: Identifiable, Hashable {
    let countryId: String
    let countryName: String
    let apps: [TripPlannerRideApp]

    var id: String { countryId }
}

private enum TripPlannerRideAppGuideStore {
    private struct AppStoreMetadata {
        let appStoreURL: String
        let iconURL: String

        var appStoreLaunchURL: URL? {
            guard let appID else { return nil }
            return URL(string: "itms-apps://itunes.apple.com/app/id\(appID)")
        }

        private var appID: String? {
            guard let idRange = appStoreURL.range(of: "/id", options: .backwards) else { return nil }
            let suffix = appStoreURL[idRange.upperBound...]
            let id = suffix.prefix { $0.isNumber }
            return id.isEmpty ? nil : String(id)
        }
    }

    private static let appStoreMetadataByName: [String: AppStoreMetadata] = [
        "13cabs": AppStoreMetadata(
            appStoreURL: "https://apps.apple.com/au/app/13cabs-ride-with-no-surge/id358640110",
            iconURL: "https://is1-ssl.mzstatic.com/image/thumb/Purple221/v4/16/3b/d4/163bd41d-fe9d-0a9f-bc42-3665d6b8b6dd/AppIcon-0-0-1x_U007emarketing-0-8-0-85-220.png/100x100bb.jpg"
        ),
        "Blacklane": AppStoreMetadata(
            appStoreURL: "https://apps.apple.com/us/app/blacklane-private-car-service/id524123600",
            iconURL: "https://is1-ssl.mzstatic.com/image/thumb/Purple221/v4/e7/92/f7/e792f730-9d78-7f64-cd0b-66570cc39512/AppIcon-0-0-1x_U007ephone-0-1-0-sRGB-85-220.png/100x100bb.jpg"
        ),
        "Bolt": AppStoreMetadata(
            appStoreURL: "https://apps.apple.com/us/app/bolt-request-a-ride/id675033630",
            iconURL: "https://is1-ssl.mzstatic.com/image/thumb/Purple221/v4/ca/f5/06/caf506f1-28a9-39a1-da28-3b3d3ff0f497/AppIcon-1x_U007emarketing-0-6-0-85-220-0.png/100x100bb.jpg"
        ),
        "Cabify": AppStoreMetadata(
            appStoreURL: "https://apps.apple.com/us/app/cabify/id476087442",
            iconURL: "https://is1-ssl.mzstatic.com/image/thumb/Purple211/v4/b9/56/13/b9561383-3514-07c3-bd38-c9cc220df5f9/AppIcon-0-0-1x_U007emarketing-0-8-0-sRGB-85-220.png/100x100bb.jpg"
        ),
        "Careem": AppStoreMetadata(
            appStoreURL: "https://apps.apple.com/us/app/careem-rides-food-grocery/id592978487",
            iconURL: "https://is1-ssl.mzstatic.com/image/thumb/Purple221/v4/48/18/3a/48183a06-afd4-accd-4a62-39f7e38f30be/SuperAppIcon-0-0-1x_U007emarketing-0-6-0-85-220.png/100x100bb.jpg"
        ),
        "DiDi": AppStoreMetadata(
            appStoreURL: "https://apps.apple.com/us/app/didi-rider-affordable-rides/id1362398401",
            iconURL: "https://is1-ssl.mzstatic.com/image/thumb/Purple221/v4/36/2a/e6/362ae61e-3c63-f9ba-8ce9-7a4228457e53/AppIcon-0-0-1x_U007emarketing-0-6-0-85-220.png/100x100bb.jpg"
        ),
        "Gett": AppStoreMetadata(
            appStoreURL: "https://apps.apple.com/us/app/gett-book-black-taxis/id449655162",
            iconURL: "https://is1-ssl.mzstatic.com/image/thumb/Purple221/v4/12/28/f0/1228f039-f963-5590-0c43-f67b0c76fe4e/AppIcon-0-0-1x_U007ephone-0-1-0-85-220.png/100x100bb.jpg"
        ),
        "GO": AppStoreMetadata(
            appStoreURL: "https://apps.apple.com/us/app/go-taxi-app-for-japan/id1254341709",
            iconURL: "https://is1-ssl.mzstatic.com/image/thumb/Purple211/v4/1a/8e/87/1a8e8767-fed5-0b07-c1f6-458403a3b1fb/AppIcon-0-0-1x_U007epad-0-1-85-220.png/100x100bb.jpg"
        ),
        "Grab": AppStoreMetadata(
            appStoreURL: "https://apps.apple.com/us/app/grab-taxi-ride-food-delivery/id647268330",
            iconURL: "https://is1-ssl.mzstatic.com/image/thumb/Purple211/v4/5d/6a/87/5d6a8793-ab9a-a7cb-ee9e-91b14f5822a4/GrabIcon-0-0-1x_U007emarketing-0-6-0-85-220.png/100x100bb.jpg"
        ),
        "Kakao T": AppStoreMetadata(
            appStoreURL: "https://apps.apple.com/us/app/kakao-t/id981110422",
            iconURL: "https://is1-ssl.mzstatic.com/image/thumb/Purple211/v4/56/57/3c/56573c99-fccf-60ae-1617-75d882be20e2/AppIcon-0-0-1x_U007emarketing-0-7-0-85-220.png/100x100bb.jpg"
        ),
        "Lyft": AppStoreMetadata(
            appStoreURL: "https://apps.apple.com/us/app/lyft/id529379082",
            iconURL: "https://is1-ssl.mzstatic.com/image/thumb/Purple211/v4/13/f7/3a/13f73a36-5702-09f6-e6e6-8b654ddf03b5/PassengerAppIcon-0-0-1x_U007ephone-0-1-85-220.png/100x100bb.jpg"
        ),
        "Maxim": AppStoreMetadata(
            appStoreURL: "https://apps.apple.com/us/app/maxim-order-a-taxi-delivery/id579985456",
            iconURL: "https://is1-ssl.mzstatic.com/image/thumb/Purple221/v4/b9/66/68/b96668fd-6627-a330-b647-805275e8958a/AppIcon-0-0-1x_U007epad-0-1-0-sRGB-85-220.png/100x100bb.jpg"
        ),
        "MyTaxi": AppStoreMetadata(
            appStoreURL: "https://apps.apple.com/us/app/mytaxi-taxi-and-delivery/id865012817",
            iconURL: "https://is1-ssl.mzstatic.com/image/thumb/Purple211/v4/5f/20/0e/5f200e6b-08d3-a70e-fd5a-c6c8cbaa704b/AppIcon-0-0-1x_U007emarketing-0-8-0-85-220.png/100x100bb.jpg"
        ),
        "TADA": AppStoreMetadata(
            appStoreURL: "https://apps.apple.com/us/app/tada-ride-hailing/id1412329684",
            iconURL: "https://is1-ssl.mzstatic.com/image/thumb/Purple211/v4/b4/ef/2f/b4ef2f25-3280-47b0-4345-2857c17e2afd/AppIcon-0-0-1x_U007ephone-0-1-0-85-220.png/100x100bb.jpg"
        ),
        "Uber": AppStoreMetadata(
            appStoreURL: "https://apps.apple.com/us/app/uber-request-a-ride/id368677368",
            iconURL: "https://is1-ssl.mzstatic.com/image/thumb/Purple221/v4/b6/fe/da/b6feda49-6004-8d01-03a4-84809ea0e7cf/AppIcon-0-0-1x_U007emarketing-0-8-0-0-85-220.png/100x100bb.jpg"
        ),
        "Yandex Go": AppStoreMetadata(
            appStoreURL: "https://apps.apple.com/us/app/yandex-go-taxi-food-market/id472650686",
            iconURL: "https://is1-ssl.mzstatic.com/image/thumb/Purple211/v4/5d/89/d9/5d89d9a6-d257-faa2-16cd-40c1d646798c/AppIcon-0-0-1x_U007emarketing-0-6-0-0-85-220.png/100x100bb.jpg"
        ),
        "Yango": AppStoreMetadata(
            appStoreURL: "https://apps.apple.com/us/app/yango-taxi-food-delivery/id1437157286",
            iconURL: "https://is1-ssl.mzstatic.com/image/thumb/Purple221/v4/39/bf/87/39bf877b-e784-b723-f316-719ead20a314/AppIcon-0-0-1x_U007emarketing-0-6-0-0-85-220.png/100x100bb.jpg"
        ),
        "inDrive": AppStoreMetadata(
            appStoreURL: "https://apps.apple.com/us/app/indrive-save-on-city-rides/id780125801",
            iconURL: "https://is1-ssl.mzstatic.com/image/thumb/Purple211/v4/b8/ff/3d/b8ff3dd0-8f70-fcac-d521-2f90ed5bb343/AppIcon-0-0-1x_U007ephone-0-1-0-sRGB-85-220.png/100x100bb.jpg"
        ),
        "taxi.eu": AppStoreMetadata(
            appStoreURL: "https://apps.apple.com/us/app/taxi-eu/id465315934",
            iconURL: "https://is1-ssl.mzstatic.com/image/thumb/Purple221/v4/c0/2f/8c/c02f8ce1-d74e-31bf-0079-c795dc2b2007/AppIcon-0-0-1x_U007emarketing-0-0-0-5-0-0-85-220.png/100x100bb.jpg"
        )
    ]

    private static let uberCountries: Set<String> = [
        "AD", "AE", "AR", "AT", "AU", "BB", "BD", "BE", "BH", "BO", "BR", "CA", "CH", "CL", "CO", "CR",
        "CZ", "DE", "DK", "DO", "EC", "EE", "EG", "ES", "FI", "FR", "GB", "GH", "GR", "GT", "HK", "HN",
        "HR", "HU", "IE", "IN", "IT", "JM", "JO", "JP", "KE", "KR", "KW", "LB", "LC", "LK", "LT", "LU",
        "MT", "MX", "NG", "NL", "NO", "NZ", "PA", "PE", "PL", "PT", "PY", "QA", "RO", "SA", "SE", "SI",
        "SK", "SV", "TR", "TW", "UA", "UG", "US", "UY", "ZA"
    ]

    private static let boltCountries: Set<String> = [
        "AL", "AT", "BA", "BE", "BG", "CH", "CZ", "DE", "DK", "EE", "FI", "FR", "GB", "GE", "GH", "HR",
        "HU", "IE", "KE", "LT", "LV", "ME", "MK", "MT", "NG", "NL", "NO", "PL", "PT", "PY", "RO", "RW",
        "SE", "SI", "SK", "TH", "TZ", "UA", "ZA"
    ]

    private static let grabCountries: Set<String> = ["KH", "ID", "MY", "MM", "PH", "SG", "TH", "VN"]
    private static let careemCountries: Set<String> = ["AE", "BH", "EG", "IQ", "JO", "KW", "MA", "QA", "SA"]
    private static let cabifyCountries: Set<String> = ["AR", "CL", "CO", "EC", "ES", "MX", "PE", "UY"]
    private static let lyftCountries: Set<String> = ["CA", "US"]
    private static let didiCountries: Set<String> = ["AU", "BR", "CL", "CN", "CO", "CR", "DO", "MX", "NZ", "PE"]
    private static let gojekCountries: Set<String> = ["ID", "SG", "VN"]
    private static let olaCountries: Set<String> = ["AU", "GB", "IN", "NZ"]
    private static let yandexGoCountries: Set<String> = ["AM", "BY", "GE", "KG", "KZ", "MD", "RS", "UZ"]
    private static let yangoCountries: Set<String> = ["AO", "CD", "CG", "CI", "CM", "GH", "MZ", "SN", "ZM"]
    private static let freeNowCountries: Set<String> = ["AT", "DE", "ES", "FR", "GB", "GR", "IE", "IT", "PL", "RO"]
    private static let taxiEuCountries: Set<String> = ["AT", "BE", "CH", "CZ", "DE", "DK", "FR", "LU", "NL", "NO", "PL"]
    private static let maximCountries: Set<String> = ["AM", "AZ", "BY", "GE", "KG", "KZ", "MD", "TJ", "UZ"]
    private static let tadaCountries: Set<String> = ["KH", "SG", "TH", "VN"]
    private static let gettCountries: Set<String> = ["GB", "IL"]
    private static let kakaoTCountries: Set<String> = ["KR"]
    private static let goJapanCountries: Set<String> = ["JP"]
    private static let thirteenCabsCountries: Set<String> = ["AU"]
    private static let myTaxiCountries: Set<String> = ["UZ"]
    private static let blacklaneCountries: Set<String> = [
        "AD", "AE", "AL", "AM", "AR", "AT", "AU", "AZ", "BA", "BB", "BD", "BE", "BG", "BH", "BR", "CA",
        "CH", "CL", "CN", "CO", "CR", "CY", "CZ", "DE", "DK", "DO", "EC", "EE", "EG", "ES", "FI", "FR",
        "GB", "GE", "GH", "GR", "GT", "HK", "HR", "HU", "ID", "IE", "IL", "IN", "IS", "IT", "JM", "JO",
        "JP", "KE", "KH", "KR", "KW", "KZ", "LB", "LK", "LT", "LU", "LV", "MA", "ME", "MK", "MT", "MX",
        "MY", "NG", "NL", "NO", "NZ", "PA", "PE", "PH", "PL", "PT", "QA", "RO", "RS", "SA", "SE", "SG",
        "SI", "SK", "TH", "TR", "TW", "UA", "US", "UY", "VN", "ZA"
    ]

    static func guides(countryIds: [String], countryNames: [String]) -> [TripPlannerCountryRideAppGuide] {
        zip(countryIds, countryNames).compactMap { rawId, rawName in
            let countryId = rawId.uppercased()
            let countryName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !countryId.isEmpty, !countryName.isEmpty else { return nil }

            return TripPlannerCountryRideAppGuide(
                countryId: countryId,
                countryName: countryName,
                apps: apps(for: countryId)
            )
        }
    }

    private static func apps(for countryId: String) -> [TripPlannerRideApp] {
        var apps: [TripPlannerRideApp] = []

        append("Uber", uberNote(for: countryId), to: &apps, when: uberCountries.contains(countryId))
        append("Lyft", String(localized: "trip_planner.apps_to_download.note.lyft"), to: &apps, when: lyftCountries.contains(countryId))
        append("Bolt", boltNote(for: countryId), to: &apps, when: boltCountries.contains(countryId))
        append("Grab", grabNote(for: countryId), to: &apps, when: grabCountries.contains(countryId))
        append("Gojek", String(localized: "trip_planner.apps_to_download.note.gojek"), to: &apps, when: gojekCountries.contains(countryId))
        append("Careem", careemNote(for: countryId), to: &apps, when: careemCountries.contains(countryId))
        append("Cabify", String(localized: "trip_planner.apps_to_download.note.cabify"), to: &apps, when: cabifyCountries.contains(countryId))
        append("DiDi", didiNote(for: countryId), to: &apps, when: didiCountries.contains(countryId))
        append("Ola", String(localized: "trip_planner.apps_to_download.note.ola"), to: &apps, when: olaCountries.contains(countryId))
        append("Yandex Go", yandexGoNote(for: countryId), to: &apps, when: yandexGoCountries.contains(countryId))
        append("Yango", String(localized: "trip_planner.apps_to_download.note.yango"), to: &apps, when: yangoCountries.contains(countryId))
        append("Free Now", String(localized: "trip_planner.apps_to_download.note.free_now"), to: &apps, when: freeNowCountries.contains(countryId))
        append("taxi.eu", String(localized: "trip_planner.apps_to_download.note.taxi_eu"), to: &apps, when: taxiEuCountries.contains(countryId))
        append("Maxim", String(localized: "trip_planner.apps_to_download.note.maxim"), to: &apps, when: maximCountries.contains(countryId))
        append("TADA", String(localized: "trip_planner.apps_to_download.note.tada"), to: &apps, when: tadaCountries.contains(countryId))
        append("Gett", String(localized: "trip_planner.apps_to_download.note.gett"), to: &apps, when: gettCountries.contains(countryId))
        append("Kakao T", String(localized: "trip_planner.apps_to_download.note.kakao_t"), to: &apps, when: kakaoTCountries.contains(countryId))
        append("GO", String(localized: "trip_planner.apps_to_download.note.go_japan"), to: &apps, when: goJapanCountries.contains(countryId))
        append("13cabs", String(localized: "trip_planner.apps_to_download.note.thirteen_cabs"), to: &apps, when: thirteenCabsCountries.contains(countryId))
        append("MyTaxi", String(localized: "trip_planner.apps_to_download.note.mytaxi"), to: &apps, when: myTaxiCountries.contains(countryId))
        append("inDrive", String(localized: "trip_planner.apps_to_download.note.indrive"), to: &apps, when: inDriveLikelyCountries.contains(countryId))
        append("Blacklane", String(localized: "trip_planner.apps_to_download.note.blacklane"), to: &apps, when: apps.isEmpty && blacklaneCountries.contains(countryId))

        return apps
    }

    private static let inDriveLikelyCountries: Set<String> = [
        "AR", "BD", "BO", "BR", "CL", "CO", "CR", "DO", "EC", "EG", "GH", "GT", "HN", "ID", "IN", "JO",
        "KE", "KZ", "MA", "MX", "NG", "NP", "PK", "PE", "PH", "SV", "TZ", "UG", "ZA"
    ]

    private static func uberNote(for countryId: String) -> String {
        switch countryId {
        case "US", "CA":
            return String(localized: "trip_planner.apps_to_download.note.uber_north_america")
        case "AE", "QA", "SA", "KW", "BH", "JO", "EG", "MA":
            return String(localized: "trip_planner.apps_to_download.note.uber_mena")
        case "IN":
            return String(localized: "trip_planner.apps_to_download.note.uber_india")
        case "JP":
            return String(localized: "trip_planner.apps_to_download.note.uber_japan")
        default:
            return String(localized: "trip_planner.apps_to_download.note.uber_default")
        }
    }

    private static func boltNote(for countryId: String) -> String {
        switch countryId {
        case "EE", "LV", "LT", "PL", "PT", "RO", "HR", "SI", "SK", "CZ", "HU", "BG", "MT", "GE":
            return String(localized: "trip_planner.apps_to_download.note.bolt_core")
        case "KE", "NG", "GH", "ZA", "TZ", "RW":
            return String(localized: "trip_planner.apps_to_download.note.bolt_africa")
        case "TH":
            return String(localized: "trip_planner.apps_to_download.note.bolt_thailand")
        default:
            return String(localized: "trip_planner.apps_to_download.note.bolt_default")
        }
    }

    private static func grabNote(for countryId: String) -> String {
        switch countryId {
        case "SG":
            return String(localized: "trip_planner.apps_to_download.note.grab_singapore")
        case "ID", "TH", "VN", "PH", "MY", "KH":
            return String(localized: "trip_planner.apps_to_download.note.grab_southeast_asia")
        default:
            return String(localized: "trip_planner.apps_to_download.note.grab_default")
        }
    }

    private static func careemNote(for countryId: String) -> String {
        switch countryId {
        case "AE":
            return String(localized: "trip_planner.apps_to_download.note.careem_uae")
        case "SA", "KW", "QA", "BH":
            return String(localized: "trip_planner.apps_to_download.note.careem_gulf")
        default:
            return String(localized: "trip_planner.apps_to_download.note.careem_default")
        }
    }

    private static func didiNote(for countryId: String) -> String {
        switch countryId {
        case "CN":
            return String(localized: "trip_planner.apps_to_download.note.didi_china")
        case "MX", "CO", "CL", "PE", "CR":
            return String(localized: "trip_planner.apps_to_download.note.didi_latin_america")
        case "AU", "NZ":
            return String(localized: "trip_planner.apps_to_download.note.didi_oceania")
        default:
            return String(localized: "trip_planner.apps_to_download.note.didi_default")
        }
    }

    private static func yandexGoNote(for countryId: String) -> String {
        switch countryId {
        case "UZ":
            return String(localized: "trip_planner.apps_to_download.note.yandex_go_uzbekistan")
        case "KZ", "KG":
            return String(localized: "trip_planner.apps_to_download.note.yandex_go_central_asia")
        case "GE":
            return String(localized: "trip_planner.apps_to_download.note.yandex_go_georgia")
        default:
            return String(localized: "trip_planner.apps_to_download.note.yandex_go_default")
        }
    }

    private static func append(_ name: String, _ note: String, to apps: inout [TripPlannerRideApp], when shouldAppend: Bool) {
        guard shouldAppend else { return }
        let metadata = appStoreMetadataByName[name]
        apps.append(TripPlannerRideApp(
            name: name,
            note: note,
            appStoreURL: metadata.flatMap { URL(string: $0.appStoreURL) },
            appStoreLaunchURL: metadata?.appStoreLaunchURL,
            iconURL: metadata.flatMap { URL(string: $0.iconURL) }
        ))
    }
}

struct TripPlannerDayPlan: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    let date: Date
    let kind: TripPlannerDayPlanKind
    let countryId: String?
    let countryName: String?
    let checklistItems: [TripPlannerChecklistItem]

    init(
        id: UUID = UUID(),
        date: Date,
        kind: TripPlannerDayPlanKind,
        countryId: String? = nil,
        countryName: String? = nil,
        checklistItems: [TripPlannerChecklistItem] = []
    ) {
        self.id = id
        self.date = Calendar.current.startOfDay(for: date)
        self.kind = kind
        self.countryId = countryId
        self.countryName = countryName
        self.checklistItems = checklistItems
    }

    enum CodingKeys: String, CodingKey {
        case id
        case date
        case kind
        case countryId
        case countryName
        case checklistItems
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        date = Calendar.current.startOfDay(for: try container.decodeFlexibleDate(forKey: .date))
        kind = try container.decode(TripPlannerDayPlanKind.self, forKey: .kind)
        countryId = try container.decodeIfPresent(String.self, forKey: .countryId)
        countryName = try container.decodeIfPresent(String.self, forKey: .countryName)
        checklistItems = try container.decodeIfPresent([TripPlannerChecklistItem].self, forKey: .checklistItems) ?? []
    }
}

enum TripPlannerExpenseCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    case accommodation
    case food
    case transportation
    case activities
    case other

    var id: String { rawValue }

    var title: String {
        switch self {
        case .accommodation: return String(localized: "trip_planner.expenses.category.accommodation")
        case .food: return String(localized: "trip_planner.expenses.category.food")
        case .transportation: return String(localized: "trip_planner.expenses.category.transportation")
        case .activities: return String(localized: "trip_planner.expenses.category.activities")
        case .other: return String(localized: "trip_planner.expenses.category.other")
        }
    }

    var tintColor: Color {
        switch self {
        case .accommodation:
            return Color(red: 0.71, green: 0.45, blue: 0.22)
        case .food:
            return Color(red: 0.78, green: 0.36, blue: 0.24)
        case .transportation:
            return Color(red: 0.20, green: 0.47, blue: 0.62)
        case .activities:
            return Color(red: 0.22, green: 0.54, blue: 0.38)
        case .other:
            return Color(red: 0.39, green: 0.39, blue: 0.42)
        }
    }

    var backgroundTint: Color {
        tintColor.opacity(0.14)
    }

    var suggestedSplitMode: TripPlannerExpenseSplitMode {
        .everyone
    }

    var splitGuidance: String {
        switch self {
        case .accommodation:
            return String(localized: "trip_planner.expenses.split_guidance.accommodation")
        case .food:
            return String(localized: "trip_planner.expenses.split_guidance.food")
        case .transportation:
            return String(localized: "trip_planner.expenses.split_guidance.transportation")
        case .activities:
            return String(localized: "trip_planner.expenses.split_guidance.activities")
        case .other:
            return String(localized: "trip_planner.expenses.split_guidance.other")
        }
    }
}

enum TripPlannerExpenseSplitMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case everyone
    case selectedPeople

    var id: String { rawValue }

    var title: String {
        switch self {
        case .everyone: return String(localized: "trip_planner.expenses.split_mode.everyone")
        case .selectedPeople: return String(localized: "trip_planner.expenses.split_mode.selected")
        }
    }
}

enum TripPlannerExpensePaymentMethod: String, Codable, CaseIterable, Identifiable, Sendable {
    case manual
    case venmo
    case applePay

    var id: String { rawValue }

    var title: String {
        switch self {
        case .manual: return String(localized: "trip_planner.expenses.manual")
        case .venmo: return String(localized: "trip_planner.expenses.venmo")
        case .applePay: return String(localized: "trip_planner.expenses.apple_pay")
        }
    }
}

struct TripPlannerExpenseShare: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    let participantId: String
    let participantName: String
    let participantUsername: String?
    let amountOwed: Double
    let isPaid: Bool
    let paymentMethod: TripPlannerExpensePaymentMethod?

    init(
        id: UUID = UUID(),
        participantId: String,
        participantName: String,
        participantUsername: String?,
        amountOwed: Double,
        isPaid: Bool = false,
        paymentMethod: TripPlannerExpensePaymentMethod? = nil
    ) {
        self.id = id
        self.participantId = participantId
        self.participantName = participantName
        self.participantUsername = participantUsername
        self.amountOwed = amountOwed
        self.isPaid = isPaid
        self.paymentMethod = paymentMethod
    }
}

struct TripPlannerReceiptDisplay: Equatable {
    enum Kind: Equatable { case recorded, estimated, amountUnavailable, currencyUnknown }
    let currencyCode: String
    let amount: Double?
    let kind: Kind
}

struct TripPlannerExpense: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    let linkedChecklistItemId: UUID?
    let category: TripPlannerExpenseCategory
    let customCategoryName: String?
    let entryCurrencyCode: String?
    /// Receipt amount in entryCurrencyCode, never reconstructed using today's rate.
    let originalAmount: Double?
    let chargedAmount: Double?
    let chargedCurrencyCode: String?
    let ledgerExchangeRate: Double?
    let ledgerExchangeRateSource: String?
    let title: String
    let totalAmount: Double
    let paidById: String
    let paidByName: String
    let paidByUsername: String?
    let splitMode: TripPlannerExpenseSplitMode
    let date: Date
    let participantIds: [String]
    let participantNames: [String]
    let shares: [TripPlannerExpenseShare]

    init(
        id: UUID = UUID(),
        linkedChecklistItemId: UUID? = nil,
        category: TripPlannerExpenseCategory = .other,
        customCategoryName: String? = nil,
        entryCurrencyCode: String? = nil,
        originalAmount: Double? = nil,
        chargedAmount: Double? = nil,
        chargedCurrencyCode: String? = nil,
        ledgerExchangeRate: Double? = nil,
        ledgerExchangeRateSource: String? = nil,
        title: String,
        totalAmount: Double,
        paidById: String,
        paidByName: String,
        paidByUsername: String?,
        splitMode: TripPlannerExpenseSplitMode,
        date: Date = Date(),
        participantIds: [String],
        participantNames: [String],
        shares: [TripPlannerExpenseShare]
    ) {
        self.id = id
        self.linkedChecklistItemId = linkedChecklistItemId
        self.category = category
        let trimmedCustomCategory = customCategoryName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.customCategoryName = trimmedCustomCategory.isEmpty ? nil : trimmedCustomCategory
        self.entryCurrencyCode = AppCurrencyCatalog.normalizedCode(entryCurrencyCode)
        self.originalAmount = originalAmount
        self.chargedAmount = chargedAmount
        self.chargedCurrencyCode = AppCurrencyCatalog.normalizedCode(chargedCurrencyCode)
        self.ledgerExchangeRate = ledgerExchangeRate
        self.ledgerExchangeRateSource = ledgerExchangeRateSource
        self.title = title
        self.totalAmount = totalAmount
        self.paidById = paidById
        self.paidByName = Self.cleanDisplayText(paidByName)
            ?? Self.cleanDisplayText(paidByUsername)
            ?? String(localized: "trip_planner.you")
        self.paidByUsername = Self.cleanDisplayText(paidByUsername)
        self.splitMode = splitMode
        self.date = date
        self.participantIds = participantIds
        self.participantNames = participantNames
        self.shares = shares
    }

    enum CodingKeys: String, CodingKey {
        case id
        case linkedChecklistItemId
        case category
        case customCategoryName
        case entryCurrencyCode
        case originalAmount
        case chargedAmount
        case chargedCurrencyCode
        case ledgerExchangeRate
        case ledgerExchangeRateSource
        case title
        case totalAmount
        case paidById
        case paidByName
        case paidByUsername
        case splitMode
        case date
        case participantIds
        case participantNames
        case shares
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        linkedChecklistItemId = try container.decodeIfPresent(UUID.self, forKey: .linkedChecklistItemId)
        category = try container.decodeIfPresent(TripPlannerExpenseCategory.self, forKey: .category) ?? .other
        let rawCustomCategoryName = try container.decodeIfPresent(String.self, forKey: .customCategoryName) ?? ""
        customCategoryName = rawCustomCategoryName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : rawCustomCategoryName.trimmingCharacters(in: .whitespacesAndNewlines)
        entryCurrencyCode = AppCurrencyCatalog.normalizedCode(
            try container.decodeIfPresent(String.self, forKey: .entryCurrencyCode)
        )
        originalAmount = try container.decodeIfPresent(Double.self, forKey: .originalAmount)
        chargedAmount = try container.decodeIfPresent(Double.self, forKey: .chargedAmount)
        chargedCurrencyCode = AppCurrencyCatalog.normalizedCode(try container.decodeIfPresent(String.self, forKey: .chargedCurrencyCode))
        ledgerExchangeRate = try container.decodeIfPresent(Double.self, forKey: .ledgerExchangeRate)
        ledgerExchangeRateSource = try container.decodeIfPresent(String.self, forKey: .ledgerExchangeRateSource)
        title = try container.decode(String.self, forKey: .title)
        totalAmount = try container.decode(Double.self, forKey: .totalAmount)
        paidById = try container.decode(String.self, forKey: .paidById)
        let decodedPaidByUsername = try container.decodeIfPresent(String.self, forKey: .paidByUsername)
        paidByName = Self.cleanDisplayText(try container.decode(String.self, forKey: .paidByName))
            ?? Self.cleanDisplayText(decodedPaidByUsername)
            ?? String(localized: "trip_planner.you")
        paidByUsername = Self.cleanDisplayText(decodedPaidByUsername)
        splitMode = try container.decode(TripPlannerExpenseSplitMode.self, forKey: .splitMode)
        date = try container.decodeFlexibleDate(forKey: .date)
        participantIds = try container.decode([String].self, forKey: .participantIds)
        participantNames = try container.decode([String].self, forKey: .participantNames)
        shares = try container.decode([TripPlannerExpenseShare].self, forKey: .shares)
    }

    /// The original entered currency, independent of the trip reporting currency.
    /// Older non-USD entries stored only the currency code and canonical USD value.
    /// Never write a reconstructed estimate back as the original receipt.
    func receiptDisplay(snapshot: ExchangeRateSnapshot?) -> TripPlannerReceiptDisplay {
        guard let code = entryCurrencyCode else {
            return TripPlannerReceiptDisplay(currencyCode: "USD", amount: totalAmount, kind: .currencyUnknown)
        }
        if let originalAmount, originalAmount.isFinite, originalAmount > 0 {
            return TripPlannerReceiptDisplay(currencyCode: code, amount: originalAmount, kind: .recorded)
        }
        if code == "USD", chargedAmount == nil {
            return TripPlannerReceiptDisplay(currencyCode: code, amount: totalAmount, kind: .recorded)
        }
        let estimate: Double?
        if chargedAmount == nil, let rate = ledgerExchangeRate, rate.isFinite, rate > 0 {
            estimate = totalAmount / rate
        } else {
            estimate = CurrencyConversion.convert(totalAmount, from: "USD", to: code, snapshot: snapshot)
        }
        if let estimate, estimate.isFinite, estimate > 0 {
            return TripPlannerReceiptDisplay(currencyCode: code, amount: estimate, kind: .estimated)
        }
        return TripPlannerReceiptDisplay(currencyCode: code, amount: nil, kind: .amountUnavailable)
    }

    var checklistReceipt: TripPlannerChecklistReceipt? {
        guard let code = entryCurrencyCode, let originalAmount,
              originalAmount.isFinite, originalAmount > 0, totalAmount.isFinite, totalAmount > 0
        else { return nil }
        return TripPlannerChecklistReceipt(currencyCode: code, amount: originalAmount,
            usdPerUnit: totalAmount / originalAmount,
            rateSource: chargedAmount != nil ? "Recorded actual charge" : (ledgerExchangeRateSource ?? "Recorded expense rate"))
    }

    /// A share follows the actual charged currency (or exact receipt currency
    /// when no distinct charge was supplied). Legacy shares remain fixed USD.
    func recordedShareDisplay(_ usdAmount: Double) -> (amount: Double, currencyCode: String) {
        let value = chargedAmount ?? originalAmount
        let code = chargedAmount != nil ? chargedCurrencyCode : entryCurrencyCode
        guard let code, let value, value.isFinite, value > 0,
              totalAmount.isFinite, totalAmount > 0 else { return (usdAmount, "USD") }
        return (usdAmount / totalAmount * value, code)
    }

    private static func cleanDisplayText(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return nil }

        let lowercased = trimmed.lowercased()
        let nullValues: Set<String> = ["null", "(null)", "nil", "<null>"]
        return nullValues.contains(lowercased) ? nil : trimmed
    }
}

struct TripPlannerTrip: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    let createdAt: Date
    let updatedAt: Date
    let title: String
    let notes: String
    let startDate: Date?
    let endDate: Date?
    let countryIds: [String]
    let countryNames: [String]
    let friendIds: [UUID]
    let friendNames: [String]
    let friends: [TripPlannerFriendSnapshot]
    let ownerId: UUID?
    let ownerSnapshot: TripPlannerFriendSnapshot?
    let plannerCurrencyCode: String?
    let availability: [TripPlannerAvailabilityProposal]
    let dayPlans: [TripPlannerDayPlan]
    let overallChecklistItems: [TripPlannerChecklistItem]
    let packingProgressEntries: [TripPlannerPackingProgress]
    let expenses: [TripPlannerExpense]

    var isGroupTrip: Bool {
        !friendIds.isEmpty
    }

    var travelerDisplayNames: [String] {
        let snapshots = friends.compactMap { friend -> String? in
            let trimmed = friend.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }

            let username = friend.username.trimmingCharacters(in: .whitespacesAndNewlines)
            return username.isEmpty ? nil : "@\(username)"
        }

        let source = snapshots.isEmpty ? friendNames : snapshots
        var seen = Set<String>()
        var ordered: [String] = []

        for rawName in source {
            let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            let normalized = trimmed
                .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: AppDisplayLocale.current)
            guard seen.insert(normalized).inserted else { continue }
            ordered.append(trimmed)
        }

        return ordered
    }

    enum CodingKeys: String, CodingKey {
        case id
        case createdAt
        case updatedAt
        case title
        case notes
        case startDate
        case endDate
        case countryIds
        case countryNames
        case friendIds
        case friendNames
        case friends
        case ownerId
        case ownerSnapshot
        case plannerCurrencyCode
        case availability
        case dayPlans
        case overallChecklistItems
        case packingProgressEntries
        case expenses
    }

    init(
        id: UUID,
        createdAt: Date,
        updatedAt: Date? = nil,
        title: String,
        notes: String,
        startDate: Date?,
        endDate: Date?,
        countryIds: [String],
        countryNames: [String],
        friendIds: [UUID],
        friendNames: [String],
        friends: [TripPlannerFriendSnapshot],
        ownerId: UUID? = nil,
        ownerSnapshot: TripPlannerFriendSnapshot? = nil,
        plannerCurrencyCode: String? = nil,
        availability: [TripPlannerAvailabilityProposal],
        dayPlans: [TripPlannerDayPlan] = [],
        overallChecklistItems: [TripPlannerChecklistItem] = [],
        packingProgressEntries: [TripPlannerPackingProgress] = [],
        expenses: [TripPlannerExpense] = []
    ) {
        self.id = id
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.title = title
        self.notes = notes
        self.startDate = startDate
        self.endDate = endDate
        self.countryIds = countryIds
        self.countryNames = countryNames
        self.friendIds = friendIds
        self.friendNames = friendNames
        self.friends = friends
        self.ownerId = ownerId
        if let ownerId {
            if let ownerSnapshot, ownerSnapshot.id == ownerId {
                self.ownerSnapshot = ownerSnapshot
            } else {
                self.ownerSnapshot = friends.first(where: { $0.id == ownerId })
            }
        } else {
            self.ownerSnapshot = nil
        }
        self.plannerCurrencyCode = AppCurrencyCatalog.normalizedCode(plannerCurrencyCode)
        self.availability = availability
        self.dayPlans = dayPlans
        self.overallChecklistItems = overallChecklistItems
        self.packingProgressEntries = packingProgressEntries
        self.expenses = expenses
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        id = try container.decode(UUID.self, forKey: .id)
        createdAt = try container.decodeFlexibleDate(forKey: .createdAt)
        updatedAt = try container.decodeFlexibleDateIfPresent(forKey: .updatedAt) ?? createdAt
        title = try container.decode(String.self, forKey: .title)
        notes = try container.decode(String.self, forKey: .notes)
        startDate = try container.decodeTripPlannerCivilDateIfPresent(forKey: .startDate)
        endDate = try container.decodeTripPlannerCivilDateIfPresent(forKey: .endDate)
        countryIds = try container.decode([String].self, forKey: .countryIds)
        countryNames = try container.decode([String].self, forKey: .countryNames)
        friendIds = try container.decodeIfPresent([UUID].self, forKey: .friendIds) ?? []
        friendNames = try container.decodeIfPresent([String].self, forKey: .friendNames) ?? []
        friends = try container.decodeIfPresent([TripPlannerFriendSnapshot].self, forKey: .friends)
            ?? zip(friendIds, friendNames).map { id, name in
                TripPlannerFriendSnapshot(
                    id: id,
                    displayName: name,
                    username: name.replacingOccurrences(of: " ", with: "").lowercased(),
                    avatarURL: nil
                )
            }
        ownerId = try container.decodeIfPresent(UUID.self, forKey: .ownerId)
        let decodedOwnerSnapshot = try container.decodeIfPresent(TripPlannerFriendSnapshot.self, forKey: .ownerSnapshot)
        if let ownerId {
            ownerSnapshot = decodedOwnerSnapshot?.id == ownerId
                ? decodedOwnerSnapshot
                : friends.first(where: { $0.id == ownerId })
        } else {
            ownerSnapshot = nil
        }
        plannerCurrencyCode = AppCurrencyCatalog.normalizedCode(
            try container.decodeIfPresent(String.self, forKey: .plannerCurrencyCode)
        )
        availability = try container.decodeIfPresent([TripPlannerAvailabilityProposal].self, forKey: .availability) ?? []
        dayPlans = try container.decodeIfPresent([TripPlannerDayPlan].self, forKey: .dayPlans) ?? []
        overallChecklistItems = try container.decodeIfPresent([TripPlannerChecklistItem].self, forKey: .overallChecklistItems) ?? []
        packingProgressEntries = try container.decodeIfPresent([TripPlannerPackingProgress].self, forKey: .packingProgressEntries) ?? []
        expenses = try container.decodeIfPresent([TripPlannerExpense].self, forKey: .expenses) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encode(title, forKey: .title)
        try container.encode(notes, forKey: .notes)
        try container.encodeTripPlannerCivilDateIfPresent(startDate, forKey: .startDate)
        try container.encodeTripPlannerCivilDateIfPresent(endDate, forKey: .endDate)
        try container.encode(countryIds, forKey: .countryIds)
        try container.encode(countryNames, forKey: .countryNames)
        try container.encode(friendIds, forKey: .friendIds)
        try container.encode(friendNames, forKey: .friendNames)
        try container.encode(friends, forKey: .friends)
        try container.encodeIfPresent(ownerId, forKey: .ownerId)
        try container.encodeIfPresent(ownerSnapshot, forKey: .ownerSnapshot)
        try container.encodeIfPresent(plannerCurrencyCode, forKey: .plannerCurrencyCode)
        try container.encode(availability, forKey: .availability)
        try container.encode(dayPlans, forKey: .dayPlans)
        try container.encode(overallChecklistItems, forKey: .overallChecklistItems)
        try container.encode(packingProgressEntries, forKey: .packingProgressEntries)
        try container.encode(expenses, forKey: .expenses)
    }

    func preparedForSync(currentUserId: UUID?) -> TripPlannerTrip {
        TripPlannerTrip(
            id: id,
            createdAt: createdAt,
            updatedAt: Date(),
            title: title,
            notes: notes,
            startDate: startDate,
            endDate: endDate,
            countryIds: countryIds,
            countryNames: countryNames,
            friendIds: friendIds,
            friendNames: friendNames,
            friends: friends,
            ownerId: ownerId ?? currentUserId,
            ownerSnapshot: effectiveOwnerSnapshot,
            plannerCurrencyCode: plannerCurrencyCode,
            availability: availability,
            dayPlans: dayPlans,
            overallChecklistItems: overallChecklistItems,
            packingProgressEntries: packingProgressEntries,
            expenses: expenses
        )
    }

    var effectiveOwnerSnapshot: TripPlannerFriendSnapshot? {
        guard let ownerId else { return nil }

        if let ownerSnapshot, ownerSnapshot.id == ownerId {
            return ownerSnapshot
        }

        return friends.first(where: { $0.id == ownerId })
    }

    func participantIDs(including currentUserId: UUID?) -> [UUID] {
        var ids: [UUID] = []
        var seen = Set<UUID>()

        func append(_ id: UUID?) {
            guard let id, seen.insert(id).inserted else { return }
            ids.append(id)
        }

        append(ownerId)
        friendIds.forEach { append($0) }
        append(currentUserId)
        return ids
    }
}

private extension KeyedDecodingContainer {
    func decodeFlexibleDate(forKey key: Key) throws -> Date {
        if let numeric = try? decode(Double.self, forKey: key) {
            return Date(timeIntervalSinceReferenceDate: numeric)
        }

        if let seconds = try? decode(Int.self, forKey: key) {
            return Date(timeIntervalSinceReferenceDate: Double(seconds))
        }

        if let string = try? decode(String.self, forKey: key) {
            if let isoDate = ISO8601DateFormatter().date(from: string) {
                return isoDate
            }

            if let timestamp = Double(string) {
                return Date(timeIntervalSinceReferenceDate: timestamp)
            }
        }

        return try decode(Date.self, forKey: key)
    }

    func decodeFlexibleDateIfPresent(forKey key: Key) throws -> Date? {
        guard contains(key), try !decodeNil(forKey: key) else { return nil }
        return try decodeFlexibleDate(forKey: key)
    }

    func decodeTripPlannerCivilDateIfPresent(forKey key: Key) throws -> Date? {
        guard contains(key), try !decodeNil(forKey: key) else { return nil }

        if let string = try? decode(String.self, forKey: key),
           let date = TripPlannerCivilDateCoding.date(from: string) {
            return date
        }

        return try decodeFlexibleDate(forKey: key)
    }
}

private extension KeyedEncodingContainer {
    mutating func encodeTripPlannerCivilDateIfPresent(_ date: Date?, forKey key: Key) throws {
        guard let date else {
            try encodeNil(forKey: key)
            return
        }

        try encode(TripPlannerCivilDateCoding.string(from: date), forKey: key)
    }
}

private enum TripPlannerCivilDateCoding {
    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    static func string(from date: Date) -> String {
        let calendar = Calendar.autoupdatingCurrent
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        guard let year = components.year,
              let month = components.month,
              let day = components.day else {
            return dateFormatter.string(from: date)
        }

        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    static func date(from string: String) -> Date? {
        guard string.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else {
            return nil
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        guard let startOfDay = dateFormatter.date(from: string) else { return nil }
        return calendar.date(bySettingHour: 12, minute: 0, second: 0, of: startOfDay)
    }

    nonisolated static func debugString(from date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return "\(formatter.string(from: date))@\(Int(date.timeIntervalSince1970))"
    }

    static func rangeText(start: Date, end: Date) -> String {
        let formatter = DateIntervalFormatter()
        formatter.locale = AppDisplayLocale.current
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter.string(from: start, to: end)
    }
}

private enum TripPlannerDayPlanBuilder {
    static func syncedDayPlans(
        existingPlans: [TripPlannerDayPlan],
        startDate: Date?,
        endDate: Date?,
        countries: [(id: String, name: String)]
    ) -> [TripPlannerDayPlan] {
        guard let startDate, let endDate else { return [] }

        let calendar = Calendar.current
        let validCountryIDs = Set(countries.map(\.id))
        let namesByID = Dictionary(uniqueKeysWithValues: countries)
        let existingByDate = Dictionary(
            uniqueKeysWithValues: existingPlans.map { (calendar.startOfDay(for: $0.date), $0) }
        )
        var mostRecentCountry: (id: String, name: String)?

        return dateRange(from: startDate, to: endDate).map { date in
            if let existing = existingByDate[date] {
                if existing.kind == .travel {
                    return TripPlannerDayPlan(
                        id: existing.id,
                        date: date,
                        kind: .travel,
                        checklistItems: syncedChecklistItems(existing.checklistItems, dayKind: .travel)
                    )
                }

                if let countryId = existing.countryId, validCountryIDs.contains(countryId) {
                    let resolvedPlan = TripPlannerDayPlan(
                        id: existing.id,
                        date: date,
                        kind: .country,
                        countryId: countryId,
                        countryName: namesByID[countryId],
                        checklistItems: syncedChecklistItems(existing.checklistItems, dayKind: .country)
                    )
                    if let countryName = resolvedPlan.countryName {
                        mostRecentCountry = (countryId, countryName)
                    }
                    return resolvedPlan
                }
            }

            if let inheritedCountry = mostRecentCountry ?? countries.first {
                return TripPlannerDayPlan(
                    date: date,
                    kind: .country,
                    countryId: inheritedCountry.id,
                    countryName: inheritedCountry.name,
                    checklistItems: syncedChecklistItems([], dayKind: .country)
                )
            }

            return TripPlannerDayPlan(
                date: date,
                kind: .travel,
                checklistItems: syncedChecklistItems([], dayKind: .travel)
            )
        }
    }

    static func syncedChecklistItems(
        _ items: [TripPlannerChecklistItem],
        dayKind: TripPlannerDayPlanKind? = nil
    ) -> [TripPlannerChecklistItem] {
        var result = items
        let hasTransportation = result.contains {
            $0.category == .transportBooking || $0.title.localizedCaseInsensitiveContains(TripPlannerChecklistTemplates.transportationTitle)
        }
        let hasAccommodation = result.contains {
            $0.category == .accommodation || $0.title.localizedCaseInsensitiveContains(TripPlannerChecklistTemplates.accommodationTitle)
        }

        if dayKind == .travel, !hasTransportation {
            result.insert(TripPlannerChecklistTemplates.defaultTransportationItem(), at: 0)
        }

        if !hasAccommodation {
            let accommodationInsertIndex = dayKind == .travel ? min(1, result.count) : 0
            result.insert(TripPlannerChecklistTemplates.defaultAccommodationItem(), at: accommodationInsertIndex)
        }

        return result
    }

    static func dateRange(from startDate: Date, to endDate: Date) -> [Date] {
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: startDate)
        let end = calendar.startOfDay(for: endDate)
        guard start <= end else { return [] }

        var dates: [Date] = []
        var current = start

        while current <= end {
            dates.append(current)
            guard let next = calendar.date(byAdding: .day, value: 1, to: current) else { break }
            current = next
        }

        return dates
    }
}

private enum TripPlannerChecklistBuilder {
    static func syncedOverallChecklistItems(
        existingItems: [TripPlannerChecklistItem],
        countries: [Country],
        groupVisaNeeds: [TripPlannerTravelerVisaNeed] = []
    ) -> [TripPlannerChecklistItem] {
        let packingItem = TripPlannerChecklistTemplates.defaultPackingItem(
            existing: existingItems.first(where: { $0.category == .packing })
        )
        let existingVisaItemsByTitle = Dictionary(
            uniqueKeysWithValues: existingItems
                .filter { $0.category == .visa }
                .map { ($0.title, $0) }
        )

        let requiredVisaItems: [TripPlannerChecklistItem]
        if !groupVisaNeeds.isEmpty {
            requiredVisaItems = groupVisaNeeds
                .sorted { lhs, rhs in
                    if lhs.travelerName != rhs.travelerName {
                        return lhs.travelerName.localizedCaseInsensitiveCompare(rhs.travelerName) == .orderedAscending
                    }
                    return lhs.countryName.localizedCaseInsensitiveCompare(rhs.countryName) == .orderedAscending
                }
                .map { need in
                    let title = "\(need.travelerName) • \(need.countryFlag) \(need.countryName)"
                    if let existing = existingVisaItemsByTitle[title] {
                        return existing
                    }
                    return TripPlannerChecklistItem(category: .visa, title: title)
                }
        } else {
            let visaPrepCountries = countries
                .filter { ["evisa", "visa_required", "entry_permit", "ban"].contains($0.visaType ?? "") }
                .sorted { $0.localizedDisplayName.localizedCaseInsensitiveCompare($1.localizedDisplayName) == .orderedAscending }

            requiredVisaItems = visaPrepCountries.map { country in
                let title = "\(country.flagEmoji) \(country.localizedDisplayName)"
                if let existing = existingVisaItemsByTitle[title] {
                    return existing
                }
                return TripPlannerChecklistItem(category: .visa, title: title)
            }
        }

        let otherItems = existingItems.filter { item in
            item.category != .visa && item.category != .packing
        }

        return requiredVisaItems + [packingItem] + otherItems
    }
}

@MainActor
final class TripPlannerStore: ObservableObject {
    @Published private(set) var trips: [TripPlannerTrip] = []
    @Published private(set) var isLoadingLocalTrips = true

    private let legacySaveKey = "trip_planner_trips_v1"
    private let guestSaveKey = "trip_planner_trips_guest_v1"
    private let supabase = SupabaseManager.shared
    private let syncService = TripPlannerSyncService(supabase: SupabaseManager.shared)
    private var cancellables = Set<AnyCancellable>()
    private var hasRequestedInitialRefresh = false
    private var hasLoadedLocalTrips = false

    init() {
        let initStart = Date().timeIntervalSinceReferenceDate
        TripPlannerDebugLog.probe("TripPlannerStore.init.start")
        observeAuthState()
        observeTripUpdates()
        TripPlannerDebugLog.probe(
            "TripPlannerStore.init.end",
            "duration=\(TripPlannerDebugLog.durationText(since: initStart))"
        )
    }

    func add(_ trip: TripPlannerTrip) {
        let syncedTrip = trip.preparedForSync(currentUserId: supabase.currentUserId)
        trips.insert(syncedTrip, at: 0)
        persistLocal()

        Task {
            await syncUpsert(syncedTrip, previousTrip: nil)
        }
    }

    func upsert(_ trip: TripPlannerTrip) {
        let syncedTrip = trip.preparedForSync(currentUserId: supabase.currentUserId)
        let previousTrip = trips.first(where: { $0.id == syncedTrip.id })

        if let index = trips.firstIndex(where: { $0.id == trip.id }) {
            trips[index] = syncedTrip
            trips.sort { $0.updatedAt > $1.updatedAt }
        } else {
            trips.insert(syncedTrip, at: 0)
        }
        persistLocal()

        Task {
            await syncUpsert(syncedTrip, previousTrip: previousTrip)
        }
    }

    func cacheOwnerSnapshot(_ snapshot: TripPlannerFriendSnapshot, forTripID tripId: UUID) {
        guard let index = trips.firstIndex(where: { $0.id == tripId }) else { return }

        let existingTrip = trips[index]
        guard existingTrip.ownerId == snapshot.id else { return }
        guard existingTrip.effectiveOwnerSnapshot != snapshot else { return }

        trips[index] = existingTrip.withOwnerSnapshot(snapshot)
        persistLocal()
    }

    enum DeleteScope {
        case justMe
        case everyone
    }

    func delete(id: UUID, scope: DeleteScope) {
        let removedTrip = trips.first(where: { $0.id == id })
        trips.removeAll { $0.id == id }
        persistLocal()

        Task {
            await syncDelete(id: id, previousTrip: removedTrip, scope: scope)
        }
    }

    private func observeAuthState() {
        TripPlannerDebugLog.probe("TripPlannerStore.observeAuthState.attach")
        supabase.authStatePublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                guard let self else { return }
                TripPlannerDebugLog.probe("TripPlannerStore.observeAuthState.event")
                Task {
                    await self.handleAuthStateChange()
                }
            }
            .store(in: &cancellables)
    }

    private func observeTripUpdates() {
        TripPlannerDebugLog.probe("TripPlannerStore.observeTripUpdates.attach")
        NotificationCenter.default.publisher(for: .sharedTripsUpdated)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                TripPlannerDebugLog.probe("TripPlannerStore.observeTripUpdates.event")
                Task {
                    await self.refreshFromRemoteIfNeeded(migrateLocalTrips: false)
                }
            }
            .store(in: &cancellables)
    }

    private func handleAuthStateChange() async {
        let start = Date().timeIntervalSinceReferenceDate
        TripPlannerDebugLog.probe("TripPlannerStore.auth_change.start")
        loadLocalIfNeeded(force: true)
        hasRequestedInitialRefresh = false
        await refreshFromRemoteIfNeeded(migrateLocalTrips: true)
        hasRequestedInitialRefresh = true
        TripPlannerDebugLog.probe(
            "TripPlannerStore.auth_change.end",
            "duration=\(TripPlannerDebugLog.durationText(since: start)) \(TripPlannerDebugLog.tripsSummary(trips))"
        )
    }

    private var localSaveKey: String {
        guard let userId = supabase.currentUserId else {
            return guestSaveKey
        }

        return "trip_planner_trips_user_\(userId.uuidString)"
    }

    private func loadLocalIfNeeded(force: Bool = false) {
        guard force || !hasLoadedLocalTrips else {
            TripPlannerDebugLog.probe(
                "TripPlannerStore.loadLocalIfNeeded.skipped",
                "force=\(force) \(TripPlannerDebugLog.tripsSummary(trips))"
            )
            return
        }

        let start = Date().timeIntervalSinceReferenceDate
        TripPlannerDebugLog.probe(
            "TripPlannerStore.loadLocalIfNeeded.start",
            "force=\(force) hasLoaded=\(hasLoadedLocalTrips) isLoading=\(isLoadingLocalTrips)"
        )
        loadLocal()
        hasLoadedLocalTrips = true
        isLoadingLocalTrips = false
        TripPlannerDebugLog.probe(
            "TripPlannerStore.loadLocalIfNeeded.end",
            "duration=\(TripPlannerDebugLog.durationText(since: start)) \(TripPlannerDebugLog.tripsSummary(trips)) isLoading=\(isLoadingLocalTrips)"
        )
    }

    private func loadLocal() {
        let start = Date().timeIntervalSinceReferenceDate
        let defaults = UserDefaults.standard
        let candidateKeys = [localSaveKey, legacySaveKey]
        TripPlannerDebugLog.probe(
            "TripPlannerStore.loadLocal.start",
            "keys=\(candidateKeys.joined(separator: ","))"
        )

        for key in candidateKeys {
            guard let data = defaults.data(forKey: key) else {
                TripPlannerDebugLog.probe("TripPlannerStore.loadLocal.miss", "key=\(key)")
                continue
            }

            TripPlannerDebugLog.probe(
                "TripPlannerStore.loadLocal.decode.start",
                "key=\(key) bytes=\(data.count)"
            )

            guard let decoded = try? TripPlannerJSONCoding.decoder.decode([TripPlannerTrip].self, from: data) else {
                TripPlannerDebugLog.probe(
                    "TripPlannerStore.loadLocal.decode.failed",
                    "key=\(key) duration=\(TripPlannerDebugLog.durationText(since: start))"
                )
                continue
            }

            trips = decoded.sorted { $0.updatedAt > $1.updatedAt }
            TripPlannerDebugLog.probe(
                "TripPlannerStore.loadLocal.decode.end",
                "key=\(key) bytes=\(data.count) \(TripPlannerDebugLog.tripsSummary(trips)) duration=\(TripPlannerDebugLog.durationText(since: start))"
            )
            return
        }

        trips = []
        TripPlannerDebugLog.probe(
            "TripPlannerStore.loadLocal.empty",
            "duration=\(TripPlannerDebugLog.durationText(since: start))"
        )
    }

    private func persistLocal() {
        let start = Date().timeIntervalSinceReferenceDate
        guard let data = try? TripPlannerJSONCoding.encoder.encode(trips) else {
            TripPlannerDebugLog.probe(
                "TripPlannerStore.persistLocal.encode_failed",
                "trips=\(trips.count) duration=\(TripPlannerDebugLog.durationText(since: start))"
            )
            return
        }
        UserDefaults.standard.set(data, forKey: localSaveKey)
        TripPlannerDebugLog.probe(
            "TripPlannerStore.persistLocal.end",
            "\(TripPlannerDebugLog.tripsSummary(trips)) bytes=\(data.count) duration=\(TripPlannerDebugLog.durationText(since: start))"
        )
    }

    private func refreshFromRemoteIfNeeded(migrateLocalTrips: Bool) async {
        let refreshStart = Date().timeIntervalSinceReferenceDate
        guard let userId = supabase.currentUserId else {
            TripPlannerDebugLog.probe(
                "TripPlannerStore.refreshRemote.no_user",
                "duration=\(TripPlannerDebugLog.durationText(since: refreshStart))"
            )
            return
        }

        let localTrips = trips
        TripPlannerDebugLog.message(
            "Refreshing remote trips for \(TripPlannerDebugLog.userLabel(userId)); local count=\(localTrips.count), migrateLocal=\(migrateLocalTrips)"
        )

        do {
            let remoteTrips = try await syncService.fetchTrips(userId: userId)
            try await applyRemoteTrips(
                remoteTrips,
                for: userId,
                localTrips: localTrips,
                migrateLocalTrips: migrateLocalTrips
            )
        } catch {
            TripPlannerDebugLog.probe(
                "TripPlannerStore.refreshRemote.failed",
                "duration=\(TripPlannerDebugLog.durationText(since: refreshStart)) error=\(String(describing: error))"
            )
        }
        TripPlannerDebugLog.probe(
            "TripPlannerStore.refreshRemote.end",
            "duration=\(TripPlannerDebugLog.durationText(since: refreshStart)) \(TripPlannerDebugLog.tripsSummary(trips)) migrateLocal=\(migrateLocalTrips)"
        )
    }

    private func applyRemoteTrips(
        _ remoteTrips: [TripPlannerTrip],
        for userId: UUID,
        localTrips: [TripPlannerTrip],
        migrateLocalTrips: Bool
    ) async throws {
        let applyStart = Date().timeIntervalSinceReferenceDate
        TripPlannerDebugLog.probe(
            "TripPlannerStore.applyRemoteTrips.start",
            "local{\(TripPlannerDebugLog.tripsSummary(localTrips))} remote{\(TripPlannerDebugLog.tripsSummary(remoteTrips))} migrateLocal=\(migrateLocalTrips)"
        )
        let mergedTrips = mergedTrips(local: localTrips, remote: remoteTrips)
        TripPlannerDebugLog.probe(
            "TripPlannerStore.applyRemoteTrips.merged",
            "\(TripPlannerDebugLog.tripsSummary(mergedTrips)) duration=\(TripPlannerDebugLog.durationText(since: applyStart))"
        )

        if migrateLocalTrips {
            let localOnlyTrips = mergedTrips.filter { mergedTrip in
                !remoteTrips.contains(where: { $0.id == mergedTrip.id })
            }
            TripPlannerDebugLog.probe(
                "TripPlannerStore.applyRemoteTrips.local_only",
                "count=\(localOnlyTrips.count)"
            )

            for trip in localOnlyTrips {
                if trip.isGroupTrip {
                    TripPlannerDebugLog.message(
                        "Skipping automatic migration for local group trip \(TripPlannerDebugLog.tripLabel(trip)); it will sync on explicit save"
                    )
                } else {
                    try await syncService.upsertTrip(userId: userId, trip: trip)
                }
            }
        }

        trips = mergedTrips
        TripPlannerDebugLog.probe("TripPlannerStore.applyRemoteTrips.assign", TripPlannerDebugLog.tripsSummary(trips))
        persistLocal()
        TripPlannerDebugLog.message(
            "Remote refresh complete for \(TripPlannerDebugLog.userLabel(userId)); remote count=\(remoteTrips.count), merged count=\(mergedTrips.count)"
        )

        if !mergedTrips.isEmpty {
            UserDefaults.standard.removeObject(forKey: legacySaveKey)
        }
        TripPlannerDebugLog.probe(
            "TripPlannerStore.applyRemoteTrips.end",
            "duration=\(TripPlannerDebugLog.durationText(since: applyStart))"
        )
    }

    private func syncUpsert(_ trip: TripPlannerTrip, previousTrip: TripPlannerTrip?) async {
        guard let userId = supabase.currentUserId else { return }

        do {
            let oldParticipantIDs = Set(previousTrip?.participantIDs(including: userId) ?? [userId])
            let newParticipantIDs = Set(trip.participantIDs(including: userId))
            let removedParticipantIDs = oldParticipantIDs.subtracting(newParticipantIDs)

            TripPlannerDebugLog.message(
                """
                Saving shared trip \(TripPlannerDebugLog.tripLabel(trip))
                actor=\(TripPlannerDebugLog.userLabel(userId))
                owner=\(TripPlannerDebugLog.userLabel(trip.ownerId))
                participants=[\(TripPlannerDebugLog.participantLabels(for: Array(newParticipantIDs)))]
                removedParticipants=[\(TripPlannerDebugLog.participantLabels(for: Array(removedParticipantIDs)))]
                """
            )

            try await syncService.shareTrip(
                trip: trip,
                participantIDs: Array(newParticipantIDs)
            )

            let remoteTrips = try await syncService.fetchTrips(userId: userId)
            trips = mergedTrips(local: trips, remote: remoteTrips)
            persistLocal()
            NotificationCenter.default.post(name: .sharedTripsUpdated, object: nil)
            TripPlannerDebugLog.message(
                "Save completed for \(TripPlannerDebugLog.tripLabel(trip)); actor now sees \(remoteTrips.count) remote trips"
            )
        } catch {
        }
    }

    private func syncDelete(id: UUID, previousTrip: TripPlannerTrip?, scope: DeleteScope) async {
        guard let userId = supabase.currentUserId else { return }

        do {
            let participantIDs = Set(previousTrip?.participantIDs(including: userId) ?? [userId])
            TripPlannerDebugLog.message(
                "Deleting trip \(id.uuidString) scope=\(scope) actor=\(TripPlannerDebugLog.userLabel(userId)) participants=[\(TripPlannerDebugLog.participantLabels(for: Array(participantIDs)))]"
            )

            switch scope {
            case .justMe:
                try await syncService.deleteTrip(userId: userId, tripId: id)
            case .everyone:
                if let previousTrip {
                    try await syncService.deleteSharedTrip(
                        trip: previousTrip,
                        participantIDs: Array(participantIDs)
                    )
                } else {
                    for participantId in participantIDs {
                        try await syncService.deleteTrip(userId: participantId, tripId: id)
                    }
                }
            }

            if scope == .justMe, let previousTrip {
                TripPlannerDebugLog.message(
                    "Removed trip \(TripPlannerDebugLog.tripLabel(previousTrip)) for current user only"
                )
            }
            NotificationCenter.default.post(name: .sharedTripsUpdated, object: nil)
        } catch {
        }
    }
}

private enum TripPlannerDeleteChoice: String, Identifiable {
    case justMe
    case everyone

    var id: String { rawValue }

    var title: String {
        switch self {
        case .justMe:
            return String(localized: "trip_planner.delete.for_me")
        case .everyone:
            return String(localized: "trip_planner.delete.for_everyone")
        }
    }

    var confirmationTitle: String {
        switch self {
        case .justMe:
            return String(localized: "trip_planner.delete.confirm_for_me_title")
        case .everyone:
            return String(localized: "trip_planner.delete.confirm_for_everyone_title")
        }
    }

    var confirmationMessage: String {
        switch self {
        case .justMe:
            return String(localized: "trip_planner.delete.confirm_for_me_message")
        case .everyone:
            return String(localized: "trip_planner.delete.confirm_for_everyone_message")
        }
    }

    var buttonRole: ButtonRole? { .destructive }

    var storeScope: TripPlannerStore.DeleteScope {
        switch self {
        case .justMe:
            return .justMe
        case .everyone:
            return .everyone
        }
    }
}
 
private extension TripPlannerStore {
    func mergedTrips(local: [TripPlannerTrip], remote: [TripPlannerTrip]) -> [TripPlannerTrip] {
        // Prefer the newest copy, but preserve richer participant metadata from
        // the other version so older local caches do not hide shared travelers.
        var mergedByID = Dictionary(uniqueKeysWithValues: local.map { ($0.id, $0) })

        for trip in remote {
            if let existing = mergedByID[trip.id] {
                mergedByID[trip.id] = existing.mergedForDisplay(with: trip)
            } else {
                mergedByID[trip.id] = trip
            }
        }

        return mergedByID.values.sorted { $0.updatedAt > $1.updatedAt }
    }
}

private extension TripPlannerTrip {
    func mergedForDisplay(with other: TripPlannerTrip) -> TripPlannerTrip {
        let preferred = updatedAt >= other.updatedAt ? self : other
        let fallback = updatedAt >= other.updatedAt ? other : self

        let mergedFriendIDs = preferred.friendIds.isEmpty ? fallback.friendIds : preferred.friendIds
        let mergedFriendNames = preferred.friendNames.isEmpty ? fallback.friendNames : preferred.friendNames

        let mergedFriends: [TripPlannerFriendSnapshot]
        if preferred.friends.isEmpty {
            mergedFriends = !fallback.friends.isEmpty
                ? fallback.friends
                : zip(mergedFriendIDs, mergedFriendNames).map { id, name in
                    TripPlannerFriendSnapshot(
                        id: id,
                        displayName: name,
                        username: name.replacingOccurrences(of: " ", with: "").lowercased(),
                        avatarURL: nil
                    )
                }
        } else {
            mergedFriends = preferred.friends
        }

        return TripPlannerTrip(
            id: preferred.id,
            createdAt: preferred.createdAt,
            updatedAt: preferred.updatedAt,
            title: preferred.title,
            notes: preferred.notes,
            startDate: preferred.startDate,
            endDate: preferred.endDate,
            countryIds: preferred.countryIds,
            countryNames: preferred.countryNames,
            friendIds: mergedFriendIDs,
            friendNames: mergedFriendNames,
            friends: mergedFriends,
            ownerId: preferred.ownerId ?? fallback.ownerId,
            ownerSnapshot: preferred.effectiveOwnerSnapshot ?? fallback.effectiveOwnerSnapshot,
            plannerCurrencyCode: preferred.plannerCurrencyCode ?? fallback.plannerCurrencyCode,
            availability: preferred.availability,
            dayPlans: preferred.dayPlans,
            overallChecklistItems: preferred.overallChecklistItems,
            packingProgressEntries: preferred.packingProgressEntries.isEmpty ? fallback.packingProgressEntries : preferred.packingProgressEntries,
            expenses: preferred.expenses
        )
    }
}

private extension TripPlannerChecklistCategory {
    var defaultExpenseCategory: TripPlannerExpenseCategory {
        switch self {
        case .accommodation:
            return .accommodation
        case .transportBooking:
            return .transportation
        case .attractionTickets:
            return .activities
        case .reservation:
            return .food
        case .visa, .insurance, .packing, .custom:
            return .other
        }
    }
}

private extension TripPlannerTrip {
    func preservingMissingState(from existing: TripPlannerTrip) -> TripPlannerTrip {
        TripPlannerTrip(
            id: id,
            createdAt: createdAt,
            updatedAt: updatedAt,
            title: title,
            notes: notes,
            startDate: startDate,
            endDate: endDate,
            countryIds: countryIds,
            countryNames: countryNames,
            friendIds: friendIds,
            friendNames: friendNames,
            friends: friends,
            ownerId: ownerId ?? existing.ownerId,
            ownerSnapshot: effectiveOwnerSnapshot ?? existing.effectiveOwnerSnapshot,
            plannerCurrencyCode: plannerCurrencyCode ?? existing.plannerCurrencyCode,
            availability: availability,
            dayPlans: dayPlans,
            overallChecklistItems: overallChecklistItems,
            packingProgressEntries: packingProgressEntries.isEmpty ? existing.packingProgressEntries : packingProgressEntries,
            expenses: expenses
        )
    }

    func withOwnerSnapshot(_ snapshot: TripPlannerFriendSnapshot?) -> TripPlannerTrip {
        TripPlannerTrip(
            id: id,
            createdAt: createdAt,
            updatedAt: updatedAt,
            title: title,
            notes: notes,
            startDate: startDate,
            endDate: endDate,
            countryIds: countryIds,
            countryNames: countryNames,
            friendIds: friendIds,
            friendNames: friendNames,
            friends: friends,
            ownerId: ownerId,
            ownerSnapshot: snapshot,
            plannerCurrencyCode: plannerCurrencyCode,
            availability: availability,
            dayPlans: dayPlans,
            overallChecklistItems: overallChecklistItems,
            packingProgressEntries: packingProgressEntries,
            expenses: expenses
        )
    }

    func applyingExpenseEditsToLinkedChecklistItems(_ updatedExpenses: [TripPlannerExpense]) -> TripPlannerTrip {
        let expensesByChecklistID = updatedExpenses.reduce(into: [UUID: TripPlannerExpense]()) { result, expense in
            guard let linkedChecklistItemId = expense.linkedChecklistItemId else { return }
            result[linkedChecklistItemId] = expense
        }

        let manualExpenses = updatedExpenses.filter { $0.linkedChecklistItemId == nil }
        var consumedManualExpenseIDs = Set<UUID>()

        func matchingManualExpense(for item: TripPlannerChecklistItem, on planDate: Date) -> TripPlannerExpense? {
            manualExpenses.first { expense in
                guard !consumedManualExpenseIDs.contains(expense.id) else { return false }
                return expense.matchesChecklistItem(item, date: item.linkedExpenseDate ?? planDate, amount: item.linkedExpenseAmount)
            }
        }

        let updatedDayPlans = dayPlans.map { plan in
            let updatedItems = plan.checklistItems.map { item in
                guard item.supportsExpenseTracking else { return item }

                if let expense = expensesByChecklistID[item.expenseSyncKey] {
                    return item
                        .updatedTitle(expense.title)
                        .updatedExpenseSync(
                            sourceItemId: item.expenseSourceItemId,
                            expenseId: expense.id,
                            amount: expense.totalAmount,
                            currencyCode: expense.entryCurrencyCode ?? item.linkedExpenseCurrencyCode,
                            date: expense.date,
                            receipt: expense.checklistReceipt
                        )
                }

                if let expense = matchingManualExpense(for: item, on: plan.date) {
                    consumedManualExpenseIDs.insert(expense.id)
                    return item
                        .updatedTitle(expense.title)
                        .updatedExpenseSync(
                            sourceItemId: item.expenseSourceItemId,
                            expenseId: expense.id,
                            amount: expense.totalAmount,
                            currencyCode: expense.entryCurrencyCode ?? item.linkedExpenseCurrencyCode,
                            date: expense.date,
                            receipt: expense.checklistReceipt
                        )
                }

                if item.hasLinkedExpenseDetails {
                    return item.updatedExpenseSync(
                        sourceItemId: item.expenseSourceItemId,
                        expenseId: nil,
                        amount: nil,
                        currencyCode: item.linkedExpenseCurrencyCode,
                        date: nil
                    )
                }

                return item
            }

            return TripPlannerDayPlan(
                id: plan.id,
                date: plan.date,
                kind: plan.kind,
                countryId: plan.countryId,
                countryName: plan.countryName,
                checklistItems: updatedItems
            )
        }

        return TripPlannerTrip(
            id: id,
            createdAt: createdAt,
            updatedAt: updatedAt,
            title: title,
            notes: notes,
            startDate: startDate,
            endDate: endDate,
            countryIds: countryIds,
            countryNames: countryNames,
            friendIds: friendIds,
            friendNames: friendNames,
            friends: friends,
            ownerId: ownerId,
            ownerSnapshot: effectiveOwnerSnapshot,
            plannerCurrencyCode: plannerCurrencyCode,
            availability: availability,
            dayPlans: updatedDayPlans,
            overallChecklistItems: overallChecklistItems,
            packingProgressEntries: packingProgressEntries,
            expenses: updatedExpenses
        )
    }

    func normalizedForPersistence(currentUser: TripPlannerFriendSnapshot?) -> TripPlannerTrip {
        let participantSnapshots = plannerExpenseParticipants(preferredCurrentUser: currentUser)
        let manualExpenses = expenses.filter { $0.linkedChecklistItemId == nil }
        var consumedManualExpenseIDs = Set<UUID>()
        let existingLinkedExpenses = expenses.reduce(into: [UUID: TripPlannerExpense]()) { result, expense in
            guard let linkedChecklistItemId = expense.linkedChecklistItemId else { return }
            result[linkedChecklistItemId] = expense
        }
        let existingExpensesByID = Dictionary(uniqueKeysWithValues: expenses.map { ($0.id, $0) })
        let sortedPlans = dayPlans.sorted { $0.date < $1.date }

        struct SharedExpenseDraft {
            let item: TripPlannerChecklistItem
            let amount: Double
            let date: Date
            let existingExpense: TripPlannerExpense?
        }

        var sharedExpenseDrafts: [UUID: SharedExpenseDraft] = [:]

        for plan in sortedPlans {
            for item in plan.checklistItems where item.supportsExpenseTracking {
                let trimmedTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let amount = item.linkedExpenseAmount, amount > 0.009, !trimmedTitle.isEmpty else {
                    continue
                }

                sharedExpenseDrafts[item.expenseSyncKey] = SharedExpenseDraft(
                    item: item,
                    amount: amount,
                    date: item.linkedExpenseDate ?? plan.date,
                    existingExpense: nil
                )
            }
        }

        for plan in sortedPlans {
            for item in plan.checklistItems where item.supportsExpenseTracking {
                guard sharedExpenseDrafts[item.expenseSyncKey] == nil,
                      let expense = matchingManualExpense(for: item, on: plan.date, excluding: consumedManualExpenseIDs) else {
                    continue
                }

                consumedManualExpenseIDs.insert(expense.id)
                sharedExpenseDrafts[item.expenseSyncKey] = SharedExpenseDraft(
                    item: item,
                    amount: expense.totalAmount,
                    date: expense.date,
                    existingExpense: expense
                )
            }
        }

        var linkedExpenses: [TripPlannerExpense] = []
        var emittedExpenseKeys = Set<UUID>()

        let updatedDayPlans = dayPlans.map { plan in
            let updatedItems = plan.checklistItems.map { item -> TripPlannerChecklistItem in
                guard item.supportsExpenseTracking else { return item }

                let expenseKey = item.expenseSyncKey
                guard let draft = sharedExpenseDrafts[expenseKey] else {
                    if item.hasLinkedExpenseDetails {
                        return item.updatedExpenseSync(
                            sourceItemId: item.expenseSourceItemId,
                            expenseId: nil,
                            amount: nil,
                            currencyCode: item.linkedExpenseCurrencyCode,
                            date: nil
                        )
                    }
                    return item
                }

                let existingExpense = existingLinkedExpenses[expenseKey]
                    ?? item.linkedExpenseId.flatMap { existingExpensesByID[$0] }
                    ?? draft.existingExpense
                    ?? matchingManualExpense(for: draft.item, on: draft.date, excluding: consumedManualExpenseIDs)
                if let existingExpense, existingExpense.linkedChecklistItemId == nil {
                    consumedManualExpenseIDs.insert(existingExpense.id)
                }
                let resolvedExpense = syncedLinkedExpense(
                    for: draft.item,
                    syncKey: expenseKey,
                    existing: existingExpense,
                    amount: draft.amount,
                    date: draft.date,
                    participantSnapshots: participantSnapshots,
                    currentUser: currentUser
                )

                if emittedExpenseKeys.insert(expenseKey).inserted {
                    linkedExpenses.append(resolvedExpense)
                }

                return item
                    .updatedTitle(resolvedExpense.title)
                    .updatedExpenseSync(
                        sourceItemId: item.expenseSourceItemId,
                        expenseId: resolvedExpense.id,
                        amount: resolvedExpense.totalAmount,
                        currencyCode: resolvedExpense.entryCurrencyCode ?? item.linkedExpenseCurrencyCode,
                        date: item.linkedExpenseDate ?? resolvedExpense.date,
                        receipt: resolvedExpense.checklistReceipt
                    )
            }

            return TripPlannerDayPlan(
                id: plan.id,
                date: plan.date,
                kind: plan.kind,
                countryId: plan.countryId,
                countryName: plan.countryName,
                checklistItems: updatedItems
            )
        }

        return TripPlannerTrip(
            id: id,
            createdAt: createdAt,
            updatedAt: updatedAt,
            title: title,
            notes: notes,
            startDate: startDate,
            endDate: endDate,
            countryIds: countryIds,
            countryNames: countryNames,
            friendIds: friendIds,
            friendNames: friendNames,
            friends: friends,
            ownerId: ownerId,
            ownerSnapshot: effectiveOwnerSnapshot,
            plannerCurrencyCode: plannerCurrencyCode,
            availability: availability,
            dayPlans: updatedDayPlans,
            overallChecklistItems: overallChecklistItems,
            packingProgressEntries: packingProgressEntries,
            expenses: TripPlannerExpensesEditorView.sortedExpenses(
                manualExpenses.filter { !consumedManualExpenseIDs.contains($0.id) } + linkedExpenses
            )
        )
    }

    private func matchingManualExpense(
        for item: TripPlannerChecklistItem,
        on planDate: Date,
        excluding consumedExpenseIDs: Set<UUID>
    ) -> TripPlannerExpense? {
        let matchDate = item.linkedExpenseDate ?? planDate
        return expenses.first { expense in
            guard expense.linkedChecklistItemId == nil,
                  !consumedExpenseIDs.contains(expense.id) else {
                return false
            }
            return expense.matchesChecklistItem(item, date: matchDate, amount: item.linkedExpenseAmount)
        }
    }

    private func plannerExpenseParticipants(preferredCurrentUser: TripPlannerFriendSnapshot?) -> [TripPlannerFriendSnapshot] {
        var ordered: [TripPlannerFriendSnapshot] = []
        var seen = Set<UUID>()

        if let preferredCurrentUser, seen.insert(preferredCurrentUser.id).inserted {
            ordered.append(preferredCurrentUser)
        } else if let currentUserId = SupabaseManager.shared.currentUserId, seen.insert(currentUserId).inserted {
            ordered.append(.currentUserFallback(userId: currentUserId))
        }

        for friend in friends where seen.insert(friend.id).inserted {
            ordered.append(friend)
        }

        if let ownerId = ownerId,
           ownerId != SupabaseManager.shared.currentUserId,
           !friends.contains(where: { $0.id == ownerId }),
           seen.insert(ownerId).inserted {
            if let effectiveOwnerSnapshot {
                ordered.append(effectiveOwnerSnapshot)
            } else {
                let profileService = ProfileService(supabase: SupabaseManager.shared)

                if let cachedOwner = profileService.memoryCachedProfile(userId: ownerId) {
                    ordered.append(
                        TripPlannerFriendSnapshot(
                            id: cachedOwner.id,
                            displayName: cachedOwner.tripDisplayName,
                            username: cachedOwner.username,
                            avatarURL: cachedOwner.avatarUrl
                        )
                    )
                } else {
                    ordered.append(.currentUserFallback(userId: ownerId))
                }
            }
        }

        return ordered
    }

    private func syncedLinkedExpense(
        for item: TripPlannerChecklistItem,
        syncKey: UUID,
        existing: TripPlannerExpense?,
        amount: Double,
        date: Date,
        participantSnapshots: [TripPlannerFriendSnapshot],
        currentUser: TripPlannerFriendSnapshot?
    ) -> TripPlannerExpense {
        let category = existing?.category ?? item.category.defaultExpenseCategory
        let payer = preferredPayer(
            existing: existing,
            participantSnapshots: participantSnapshots,
            currentUser: currentUser
        )

        let participantIDs: [String]
        if let existing {
            participantIDs = existing.participantIds
        } else {
            let defaultIDs = defaultParticipantIDs(for: category, payerId: payer.id.uuidString, participantSnapshots: participantSnapshots)
            participantIDs = defaultIDs.isEmpty ? [payer.id.uuidString] : defaultIDs
        }

        let participantNamesByID = Dictionary(
            uniqueKeysWithValues: participantSnapshots.map {
                ($0.id.uuidString, $0.displayName)
            }
        )
        let selectedNames = participantIDs.compactMap { participantNamesByID[$0] }
        let existingShareStates = Dictionary(
            uniqueKeysWithValues: (existing?.shares ?? []).map {
                ($0.participantId, $0)
            }
        )
        let shares = syncedShares(
            amount: amount,
            payerId: payer.id.uuidString,
            participantIDs: participantIDs,
            participantSnapshots: participantSnapshots,
            existingShareStates: existing?.totalAmount == amount ? existingShareStates : [:]
        )

        let receipt = item.linkedExpenseReceipt
        let sameLedger = existing?.totalAmount == amount

        return TripPlannerExpense(
            id: existing?.id ?? item.linkedExpenseId ?? UUID(),
            linkedChecklistItemId: syncKey,
            category: category,
            customCategoryName: existing?.customCategoryName,
            entryCurrencyCode: receipt?.currencyCode ?? (sameLedger
                ? (existing?.entryCurrencyCode ?? item.linkedExpenseCurrencyCode)
                : (item.linkedExpenseCurrencyCode ?? existing?.entryCurrencyCode)),
            originalAmount: receipt?.amount ?? (sameLedger ? existing?.originalAmount : nil),
            chargedAmount: sameLedger ? existing?.chargedAmount : nil,
            chargedCurrencyCode: sameLedger ? existing?.chargedCurrencyCode : nil,
            ledgerExchangeRate: sameLedger && existing?.chargedAmount != nil ? existing?.ledgerExchangeRate
                : (receipt?.usdPerUnit ?? (sameLedger ? existing?.ledgerExchangeRate : nil)),
            ledgerExchangeRateSource: sameLedger && existing?.chargedAmount != nil ? existing?.ledgerExchangeRateSource
                : (receipt?.rateSource ?? (sameLedger ? existing?.ledgerExchangeRateSource : nil)),
            title: item.title.trimmingCharacters(in: .whitespacesAndNewlines),
            totalAmount: amount,
            paidById: existing?.paidById ?? payer.id.uuidString,
            paidByName: existing?.paidByName ?? payer.displayName,
            paidByUsername: existing?.paidByUsername ?? payer.username,
            splitMode: existing?.splitMode ?? category.suggestedSplitMode,
            date: date,
            participantIds: participantIDs,
            participantNames: selectedNames,
            shares: shares
        )
    }

    private func preferredPayer(
        existing: TripPlannerExpense?,
        participantSnapshots: [TripPlannerFriendSnapshot],
        currentUser: TripPlannerFriendSnapshot?
    ) -> TripPlannerFriendSnapshot {
        if
            let existing,
            let match = participantSnapshots.first(where: { $0.id.uuidString == existing.paidById })
        {
            return match
        }

        if let currentUser {
            return currentUser
        }

        if let first = participantSnapshots.first {
            return first
        }

        let fallbackId = ownerId ?? SupabaseManager.shared.currentUserId ?? UUID()
        return .currentUserFallback(userId: fallbackId)
    }

    private func defaultParticipantIDs(
        for category: TripPlannerExpenseCategory,
        payerId: String,
        participantSnapshots: [TripPlannerFriendSnapshot]
    ) -> [String] {
        switch category.suggestedSplitMode {
        case .everyone:
            return participantSnapshots.map { $0.id.uuidString }
        case .selectedPeople:
            return [payerId]
        }
    }

    private func syncedShares(
        amount: Double,
        payerId: String,
        participantIDs: [String],
        participantSnapshots: [TripPlannerFriendSnapshot],
        existingShareStates: [String: TripPlannerExpenseShare]
    ) -> [TripPlannerExpenseShare] {
        let beneficiaryIDs = participantIDs
        let shareAmount = participantIDs.isEmpty ? 0 : amount / Double(participantIDs.count)
        let snapshotsByID = Dictionary(
            uniqueKeysWithValues: participantSnapshots.map { ($0.id.uuidString, $0) }
        )

        return beneficiaryIDs.map { participantId in
            let snapshot = snapshotsByID[participantId]
            let existingShare = existingShareStates[participantId]
            return TripPlannerExpenseShare(
                id: existingShare?.id ?? UUID(),
                participantId: participantId,
                participantName: snapshot?.displayName ?? existingShare?.participantName ?? "Traveler",
                participantUsername: snapshot?.username ?? existingShare?.participantUsername,
                amountOwed: existingShare?.amountOwed ?? shareAmount,
                isPaid: participantId == payerId || (existingShare?.isPaid ?? false),
                paymentMethod: participantId == payerId ? .manual : existingShare?.paymentMethod
            )
        }
    }
}

private extension String {
    var plannerTrimmedNilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var detectedURLs: [URL] {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return []
        }

        let range = NSRange(startIndex..., in: self)
        var urls: [URL] = []
        var seen = Set<String>()

        detector.enumerateMatches(in: self, options: [], range: range) { match, _, _ in
            guard let url = match?.url else { return }
            let absolute = url.absoluteString
            guard seen.insert(absolute).inserted else { return }
            urls.append(url)
        }

        return urls
    }
}

private struct TripPlannerDetectedLinkList: View {
    let text: String

    private var urls: [URL] {
        text.detectedURLs
    }

    var body: some View {
        if !urls.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(urls, id: \.absoluteString) { url in
                    Link(destination: url) {
                        HStack(spacing: 8) {
                            Image(systemName: "link")
                                .font(.system(size: 12, weight: .bold))
                            Text(linkLabel(for: url))
                                .font(.system(size: 12, weight: .semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(Color(red: 0.13, green: 0.34, blue: 0.60))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(
                            Capsule()
                                .fill(Color.white.opacity(0.9))
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func linkLabel(for url: URL) -> String {
        if let host = url.host, !host.isEmpty {
            return "\(host)\(url.path.isEmpty ? "" : url.path)"
        }
        return url.absoluteString
    }
}

extension TripPlannerStore {
    @MainActor
    func loadInitialTripsIfNeeded() async {
        let start = Date().timeIntervalSinceReferenceDate
        guard !hasRequestedInitialRefresh else {
            TripPlannerDebugLog.probe(
                "TripPlannerStore.loadInitialTripsIfNeeded.skipped",
                "duration=\(TripPlannerDebugLog.durationText(since: start))"
            )
            return
        }

        TripPlannerDebugLog.probe("TripPlannerStore.loadInitialTripsIfNeeded.start")
        hasRequestedInitialRefresh = true
        loadLocalIfNeeded()
        await refreshFromRemoteIfNeeded(migrateLocalTrips: true)
        TripPlannerDebugLog.probe(
            "TripPlannerStore.loadInitialTripsIfNeeded.end",
            "duration=\(TripPlannerDebugLog.durationText(since: start)) trips=\(trips.count)"
        )
    }

    func refresh() async {
        TripPlannerDebugLog.probe("TripPlannerStore.refresh.manual.start")
        await refreshFromRemoteIfNeeded(migrateLocalTrips: false)
        TripPlannerDebugLog.probe("TripPlannerStore.refresh.manual.end", "trips=\(trips.count)")
    }

    func refresh(using remoteTrips: [TripPlannerTrip], userId: UUID) async {
        let start = Date().timeIntervalSinceReferenceDate
        let localTrips = trips
        TripPlannerDebugLog.message(
            "Refreshing remote trips for \(TripPlannerDebugLog.userLabel(userId)); local count=\(localTrips.count), migrateLocal=false"
        )

        do {
            try await applyRemoteTrips(
                remoteTrips,
                for: userId,
                localTrips: localTrips,
                migrateLocalTrips: false
            )
        } catch {
            TripPlannerDebugLog.probe(
                "TripPlannerStore.refresh.prefetched.failed",
                "duration=\(TripPlannerDebugLog.durationText(since: start)) error=\(String(describing: error))"
            )
        }
        TripPlannerDebugLog.probe(
            "TripPlannerStore.refresh.prefetched.end",
            "duration=\(TripPlannerDebugLog.durationText(since: start)) trips=\(trips.count) remote=\(remoteTrips.count)"
        )
    }
}

private struct TripPlannerRemoteTripRow: Codable {
    let userId: UUID
    let tripId: UUID
    let tripData: TripPlannerTrip

    enum CodingKeys: String, CodingKey {
        case userId = "user_id"
        case tripId = "trip_id"
        case tripData = "trip_data"
    }
}

private struct TripPlannerRemoteTripMutationRow: Codable {
    let userId: UUID
    let tripId: UUID
    let tripData: TripPlannerTrip

    enum CodingKeys: String, CodingKey {
        case userId = "user_id"
        case tripId = "trip_id"
        case tripData = "trip_data"
    }
}

private enum TripPlannerFetchPolicy {
    case standard
    case networkOnly
}

private actor TripPlannerFetchCache {
    struct Entry {
        let trips: [TripPlannerTrip]
        let fetchedAt: Date
    }

    private var entries: [UUID: Entry] = [:]
    private var inFlightTasks: [UUID: Task<[TripPlannerTrip], Error>] = [:]

    func cachedTrips(for userId: UUID, maxAge: TimeInterval) -> [TripPlannerTrip]? {
        guard let entry = entries[userId] else {
            TripPlannerDebugLog.probe(
                "TripPlannerFetchCache.cachedTrips.miss",
                "user=\(TripPlannerDebugLog.userLabel(userId))"
            )
            return nil
        }
        guard Date().timeIntervalSince(entry.fetchedAt) <= maxAge else {
            TripPlannerDebugLog.probe(
                "TripPlannerFetchCache.cachedTrips.expired",
                "user=\(TripPlannerDebugLog.userLabel(userId)) age=\(TripPlannerDebugLog.durationText(since: entry.fetchedAt.timeIntervalSinceReferenceDate)) maxAge=\(Int(maxAge))s trips=\(entry.trips.count)"
            )
            entries[userId] = nil
            return nil
        }
        TripPlannerDebugLog.probe(
            "TripPlannerFetchCache.cachedTrips.hit",
            "user=\(TripPlannerDebugLog.userLabel(userId)) age=\(TripPlannerDebugLog.durationText(since: entry.fetchedAt.timeIntervalSinceReferenceDate)) trips=\(entry.trips.count)"
        )
        return entry.trips
    }

    func inFlightTask(for userId: UUID) -> Task<[TripPlannerTrip], Error>? {
        let task = inFlightTasks[userId]
        TripPlannerDebugLog.probe(
            task == nil ? "TripPlannerFetchCache.inFlightTask.miss" : "TripPlannerFetchCache.inFlightTask.hit",
            "user=\(TripPlannerDebugLog.userLabel(userId))"
        )
        return task
    }

    func storeInFlightTask(_ task: Task<[TripPlannerTrip], Error>, for userId: UUID) {
        inFlightTasks[userId] = task
        TripPlannerDebugLog.probe(
            "TripPlannerFetchCache.storeInFlightTask",
            "user=\(TripPlannerDebugLog.userLabel(userId))"
        )
    }

    func clearInFlightTask(for userId: UUID) {
        inFlightTasks[userId] = nil
        TripPlannerDebugLog.probe(
            "TripPlannerFetchCache.clearInFlightTask",
            "user=\(TripPlannerDebugLog.userLabel(userId))"
        )
    }

    func storeTrips(_ trips: [TripPlannerTrip], for userId: UUID) {
        entries[userId] = Entry(trips: trips, fetchedAt: Date())
        TripPlannerDebugLog.probe(
            "TripPlannerFetchCache.storeTrips",
            "user=\(TripPlannerDebugLog.userLabel(userId)) trips=\(trips.count)"
        )
    }

    func invalidate(userIds: [UUID]) {
        for userId in userIds {
            entries[userId] = nil
            inFlightTasks[userId]?.cancel()
            inFlightTasks[userId] = nil
            TripPlannerDebugLog.probe(
                "TripPlannerFetchCache.invalidate",
                "user=\(TripPlannerDebugLog.userLabel(userId))"
            )
        }
    }
}

private struct TripPlannerSyncService {
    let supabase: SupabaseManager

    private static let fetchCache = TripPlannerFetchCache()
    private static let cacheMaxAge: TimeInterval = 30

    static func invalidateCache(for userIds: [UUID]) async {
        await fetchCache.invalidate(userIds: userIds)
    }

    func fetchTrips(userId: UUID, policy: TripPlannerFetchPolicy = .standard) async throws -> [TripPlannerTrip] {
        let start = Date().timeIntervalSinceReferenceDate
        TripPlannerDebugLog.probe(
            "TripPlannerSyncService.fetchTrips.start",
            "user=\(TripPlannerDebugLog.userLabel(userId)) policy=\(policy)"
        )

        if policy == .standard,
           let cachedTrips = await Self.fetchCache.cachedTrips(for: userId, maxAge: Self.cacheMaxAge) {
            TripPlannerDebugLog.message(
                "Using cached trip rows for user \(TripPlannerDebugLog.userLabel(userId)) count=\(cachedTrips.count)"
            )
            TripPlannerDebugLog.probe(
                "TripPlannerSyncService.fetchTrips.cache_hit",
                "count=\(cachedTrips.count) duration=\(TripPlannerDebugLog.durationText(since: start))"
            )
            return cachedTrips
        }

        if let inFlightTask = await Self.fetchCache.inFlightTask(for: userId) {
            TripPlannerDebugLog.message(
                "Awaiting in-flight trip fetch for user \(TripPlannerDebugLog.userLabel(userId))"
            )
            let waitStart = Date().timeIntervalSinceReferenceDate
            let trips = try await inFlightTask.value
            TripPlannerDebugLog.probe(
                "TripPlannerSyncService.fetchTrips.in_flight_resolved",
                "count=\(trips.count) wait=\(TripPlannerDebugLog.durationText(since: waitStart)) total=\(TripPlannerDebugLog.durationText(since: start))"
            )
            return trips
        }

        let fetchTask = Task<[TripPlannerTrip], Error> {
            let networkStart = Date().timeIntervalSinceReferenceDate
            TripPlannerDebugLog.probe(
                "TripPlannerSyncService.fetchTrips.network.start",
                "user=\(TripPlannerDebugLog.userLabel(userId))"
            )
            TripPlannerDebugLog.probe(
                "TripPlannerSyncService.fetchTrips.supabase.execute.before",
                "table=user_trip_plans columns=user_id,trip_id,trip_data user=\(TripPlannerDebugLog.userLabel(userId))"
            )
            let rows: [TripPlannerRemoteTripRow] = try await supabase.client
                .from("user_trip_plans")
                .select("user_id,trip_id,trip_data")
                .eq("user_id", value: userId.uuidString)
                .execute()
                .value
            let rowBytes = (try? TripPlannerJSONCoding.encoder.encode(rows).count) ?? -1
            TripPlannerDebugLog.probe(
                "TripPlannerSyncService.fetchTrips.network.rows",
                "rows=\(rows.count) approxBytes=\(rowBytes) duration=\(TripPlannerDebugLog.durationText(since: networkStart))"
            )

            TripPlannerDebugLog.message(
                "Fetched \(rows.count) raw trip rows for user \(TripPlannerDebugLog.userLabel(userId)): [\(rows.map { $0.tripId.uuidString }.joined(separator: ", "))]"
            )

            let mapStart = Date().timeIntervalSinceReferenceDate
            let trips = rows
                .map(\.tripData)
                .sorted { $0.createdAt > $1.createdAt }
            TripPlannerDebugLog.probe(
                "TripPlannerSyncService.fetchTrips.decode_sort.end",
                "\(TripPlannerDebugLog.tripsSummary(trips)) duration=\(TripPlannerDebugLog.durationText(since: mapStart))"
            )
            TripPlannerDebugLog.probe(
                "TripPlannerSyncService.fetchTrips.date_summary",
                TripPlannerDebugLog.tripDateSummary(trips)
            )
            return trips
        }

        TripPlannerDebugLog.probe("TripPlannerSyncService.fetchTrips.in_flight_store")
        await Self.fetchCache.storeInFlightTask(fetchTask, for: userId)

        do {
            let trips = try await fetchTask.value
            await Self.fetchCache.storeTrips(trips, for: userId)
            await Self.fetchCache.clearInFlightTask(for: userId)
            TripPlannerDebugLog.probe(
                "TripPlannerSyncService.fetchTrips.end",
                "count=\(trips.count) duration=\(TripPlannerDebugLog.durationText(since: start))"
            )
            return trips
        } catch {
            await Self.fetchCache.clearInFlightTask(for: userId)
            TripPlannerDebugLog.probe(
                "TripPlannerSyncService.fetchTrips.failed",
                "duration=\(TripPlannerDebugLog.durationText(since: start)) error=\(String(describing: error))"
            )
            throw error
        }
    }

    func upsertTrip(userId: UUID, trip: TripPlannerTrip) async throws {
        await Self.invalidateCache(for: [userId])
        TripPlannerDebugLog.message("Attempting row upsert for user \(userId.uuidString) trip \(TripPlannerDebugLog.tripLabel(trip))")
        try await deleteTrip(userId: userId, tripId: trip.id)

        try await supabase.client
            .from("user_trip_plans")
            .insert(
                TripPlannerRemoteTripMutationRow(
                    userId: userId,
                    tripId: trip.id,
                    tripData: trip
                )
            )
            .execute()
        TripPlannerDebugLog.message("Row upsert succeeded for user \(userId.uuidString) trip \(trip.id.uuidString)")
    }

    func shareTrip(trip: TripPlannerTrip, participantIDs: [UUID]) async throws {
        await Self.invalidateCache(for: participantIDs)
        let payload = try encodedTripPayload(trip)
        TripPlannerDebugLog.message(
            """
            Calling share_trip_plan for \(TripPlannerDebugLog.tripLabel(trip))
            participants=[\(TripPlannerDebugLog.participantLabels(for: participantIDs))]
            """
        )

        try await supabase.client.rpc(
            "share_trip_plan",
            params: rpcParams(
                participantIDs: participantIDs,
                tripID: trip.id,
                tripPayload: payload
            )
        )
        .execute()

        TripPlannerDebugLog.message("share_trip_plan succeeded for \(trip.id.uuidString)")
    }

    func deleteSharedTrip(trip: TripPlannerTrip, participantIDs: [UUID]) async throws {
        await Self.invalidateCache(for: participantIDs)
        let payload = try encodedTripPayload(trip)
        TripPlannerDebugLog.message(
            """
            Calling delete_shared_trip_plan for \(TripPlannerDebugLog.tripLabel(trip))
            participants=[\(TripPlannerDebugLog.participantLabels(for: participantIDs))]
            """
        )

        try await supabase.client.rpc(
            "delete_shared_trip_plan",
            params: rpcParams(
                participantIDs: participantIDs,
                tripID: trip.id,
                tripPayload: payload
            )
        )
        .execute()

        TripPlannerDebugLog.message("delete_shared_trip_plan succeeded for \(trip.id.uuidString)")
    }

    func deleteTrip(userId: UUID, tripId: UUID) async throws {
        await Self.invalidateCache(for: [userId])
        TripPlannerDebugLog.message("Attempting row delete for user \(userId.uuidString) trip \(tripId.uuidString)")
        try await supabase.client
            .from("user_trip_plans")
            .delete()
            .eq("user_id", value: userId.uuidString)
            .eq("trip_id", value: tripId.uuidString)
            .execute()
        TripPlannerDebugLog.message("Row delete succeeded for user \(userId.uuidString) trip \(tripId.uuidString)")
    }

    private func encodedTripPayload(_ trip: TripPlannerTrip) throws -> String {
        let data = try TripPlannerJSONCoding.encoder.encode(trip)
        guard let payload = String(data: data, encoding: .utf8) else {
            throw NSError(
                domain: "TripPlannerSyncService",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Unable to encode trip payload as UTF-8"]
            )
        }
        return payload
    }

    private func rpcParams(
        participantIDs: [UUID],
        tripID: UUID,
        tripPayload: String
    ) -> JSONObject {
        [
            "p_target_user_ids": .array(participantIDs.map { .string($0.uuidString) }),
            "p_trip_id": .string(tripID.uuidString),
            "p_trip_payload": .string(tripPayload)
        ]
    }
}

private enum TripPlannerJSONCoding {
    static let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    static let fallbackFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()

            if let string = try? container.decode(String.self) {
                if let date = formatter.date(from: string) ?? fallbackFormatter.date(from: string) {
                    return date
                }
                if let timestamp = Double(string) {
                    return Date(timeIntervalSinceReferenceDate: timestamp)
                }
            }

            if let timestamp = try? container.decode(Double.self) {
                return Date(timeIntervalSinceReferenceDate: timestamp)
            }

            if let timestamp = try? container.decode(Int.self) {
                return Date(timeIntervalSinceReferenceDate: Double(timestamp))
            }

            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported Trip Planner date value"
            )
        }
        return decoder
    }()
}

private struct TripPlannerCalendarDraft: Identifiable {
    let id = UUID()
    let store: EKEventStore
    let event: EKEvent
}

struct TripPlannerView: View {
    @EnvironmentObject private var sessionManager: SessionManager
    @EnvironmentObject private var sharedTripInbox: SharedTripInboxStore
    @StateObject private var store: TripPlannerStore
    @State private var calendarDraft: TripPlannerCalendarDraft?
    @State private var calendarError: String?
    @State private var pendingDeleteTrip: TripPlannerTrip?
    @State private var pendingDeleteChoice: TripPlannerDeleteChoice?
    @State private var currentUserSnapshot: TripPlannerFriendSnapshot?
    @State private var ownerSnapshotsByTripID: [UUID: TripPlannerFriendSnapshot] = [:]
    @State private var preparedUserId: UUID?
    @State private var hasPreparedUser = false
    @State private var selectedTripForDetail: TripPlannerTrip?
    @State private var selectedCountryForDetail: Country?
    @State private var showsNotificationCenter = false
    @State private var inboxTripToOpen: TripPlannerTrip?

    private let profileService: ProfileService
    private let syncService: TripPlannerSyncService

    init() {
        TripPlannerDebugLog.probe("TripPlannerView.init.start")
        let profileService = ProfileService(supabase: SupabaseManager.shared)
        self.profileService = profileService
        self.syncService = TripPlannerSyncService(supabase: SupabaseManager.shared)
        _store = StateObject(wrappedValue: TripPlannerStore())
        _currentUserSnapshot = State(initialValue: nil)
        TripPlannerDebugLog.probe("TripPlannerView.init.end")
    }

    private var pendingSharedTripIDs: Set<UUID> {
        Set(sharedTripInbox.notifications.map { $0.trip.id })
    }

    private var ownerPreloadKey: String {
        let userKey = sessionManager.userId?.uuidString ?? "nil-user"
        let tripKey = store.trips.map { $0.id.uuidString }.joined(separator: ",")
        return "\(userKey)|\(tripKey)"
    }

    var body: some View {
        ZStack {
            Theme.pageBackground("travel5")
                .ignoresSafeArea()

            VStack(spacing: 0) {
                Theme.titleBanner(String(localized: "trip_planner.title"))

                Button {
                    showsNotificationCenter = true
                } label: {
                    TripPlannerNotificationSummary(count: sharedTripInbox.pendingCount)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, Theme.pageHorizontalInset)
                .padding(.top, 12)
                .padding(.bottom, 4)

                ScrollView {
                    VStack(spacing: 20) {
                        if store.isLoadingLocalTrips {
                            TripPlannerLoadingStateCard()
                                .onAppear {
                                    TripPlannerDebugLog.probe(
                                        "TripPlannerView.loading_card.appear",
                                        "trips=\(store.trips.count) user=\(TripPlannerDebugLog.userLabel(sessionManager.userId))"
                                    )
                                }
                                .onDisappear {
                                    TripPlannerDebugLog.probe(
                                        "TripPlannerView.loading_card.disappear",
                                        "trips=\(store.trips.count) user=\(TripPlannerDebugLog.userLabel(sessionManager.userId))"
                                    )
                                }
                        } else if store.trips.isEmpty {
                            NavigationLink {
                                TripPlannerComposerView { trip in
                                    store.add(trip)
                                }
                            } label: {
                                TripPlannerEmptyStateCard()
                            }
                            .buttonStyle(.plain)
                        } else {
                            LazyVStack(spacing: 14) {
                                ForEach(store.trips) { trip in
                                    TripPlannerSavedTripCard(
                                        trip: trip,
                                        isNewSharedTrip: pendingSharedTripIDs.contains(trip.id),
                                        currentUserSnapshot: currentUserSnapshot,
                                        ownerSnapshot: ownerSnapshotsByTripID[trip.id],
                                        onOpen: {
                                            TripPlannerDebugLog.probe(
                                                "TripPlannerView.trip_card.open",
                                                TripPlannerDebugLog.tripLabel(trip)
                                            )
                                            selectedTripForDetail = trip
                                        },
                                        onDelete: {
                                            pendingDeleteTrip = trip
                                        }
                                    )
                                }
                            }
                        }
                    }
                    .padding(.horizontal, Theme.pageHorizontalInset)
                    .padding(.top, 18)
                    .padding(.bottom, 32)
                }
                .scrollIndicators(.hidden)
                .refreshable {
                    let refreshStart = Date().timeIntervalSinceReferenceDate
                    TripPlannerDebugLog.probe(
                        "TripPlannerView.refreshable.start",
                        "trips=\(store.trips.count) pendingInbox=\(sharedTripInbox.notifications.count)"
                    )
                    Task {
                        await loadCurrentUserSnapshot()
                    }

                    if let userId = sessionManager.userId {
                        do {
                            let remoteTrips = try await syncService.fetchTrips(userId: userId, policy: .networkOnly)
                            await store.refresh(using: remoteTrips, userId: userId)
                            sharedTripInbox.refresh(using: remoteTrips, userId: userId)
                        } catch {
                            async let tripRefresh: Void = store.refresh()
                            async let inboxRefresh: Void = sharedTripInbox.refresh()
                            _ = await (tripRefresh, inboxRefresh)
                        }
                    } else {
                        await store.refresh()
                    }

                    await preloadTripOwnerProfiles()
                    TripPlannerDebugLog.probe(
                        "TripPlannerView.refreshable.end",
                        "duration=\(TripPlannerDebugLog.durationText(since: refreshStart)) trips=\(store.trips.count) pendingInbox=\(sharedTripInbox.notifications.count)"
                    )
                }
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .tripPlannerNavigationChrome {
            NavigationLink {
                TripPlannerComposerView { trip in
                    store.add(trip)
                }
            } label: {
                ZStack {
                    Circle()
                        .fill(Color.white.opacity(0.94))
                        .frame(width: 40, height: 40)
                        .shadow(color: .black.opacity(0.12), radius: 10, y: 4)

                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .black))
                        .foregroundStyle(.black)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "trip_planner.new_trip"))
        }
        .sheet(item: $calendarDraft) { draft in
            TripPlannerCalendarSheet(draft: draft)
        }
        .sheet(isPresented: $showsNotificationCenter, onDismiss: {
            if let trip = inboxTripToOpen {
                selectedTripForDetail = trip
                inboxTripToOpen = nil
            }
        }) {
            TripPlannerNotificationCenterView(trips: store.trips) { trip in
                inboxTripToOpen = trip
                showsNotificationCenter = false
            }
            .environmentObject(sharedTripInbox)
        }
        .alert(String(localized: "trip_planner.calendar_access"), isPresented: Binding(
            get: { calendarError != nil },
            set: { newValue in
                if !newValue {
                    calendarError = nil
                }
            }
        )) {
            Button(String(localized: "common.ok"), role: .cancel) {}
        } message: {
            Text(calendarError ?? "")
        }
        .confirmationDialog(
            String(localized: "trip_planner.delete.title"),
            isPresented: Binding(
                get: { pendingDeleteTrip != nil && pendingDeleteChoice == nil },
                set: { newValue in
                    if !newValue, pendingDeleteChoice == nil {
                        pendingDeleteTrip = nil
                    }
                }
            )
        ) {
            Button(String(localized: "trip_planner.delete.for_me"), role: .destructive) {
                pendingDeleteChoice = .justMe
            }

            Button(String(localized: "trip_planner.delete.for_everyone"), role: .destructive) {
                pendingDeleteChoice = .everyone
            }

            Button(String(localized: "common.cancel"), role: .cancel) {
                pendingDeleteTrip = nil
            }
        } message: {
            Text("trip_planner.delete.options_message")
        }
        .alert(
            pendingDeleteChoice?.confirmationTitle ?? String(localized: "trip_planner.delete.title"),
            isPresented: Binding(
                get: { pendingDeleteChoice != nil },
                set: { newValue in
                    if !newValue {
                        pendingDeleteChoice = nil
                    }
                }
            ),
            presenting: pendingDeleteChoice
        ) { choice in
            Button(choice.title, role: .destructive) {
                if let trip = pendingDeleteTrip {
                    store.delete(id: trip.id, scope: choice.storeScope)
                }
                pendingDeleteTrip = nil
                pendingDeleteChoice = nil
            }

            Button(String(localized: "common.cancel"), role: .cancel) {
                pendingDeleteChoice = nil
            }
        } message: { choice in
            Text(choice.confirmationMessage)
        }
        .task(id: sessionManager.userId) {
            guard !hasPreparedUser || preparedUserId != sessionManager.userId else { return }
            hasPreparedUser = true
            let loadStart = Date().timeIntervalSinceReferenceDate
            preparedUserId = sessionManager.userId
            TripPlannerDebugLog.probe(
                "TripPlannerView.task.enter",
                "user=\(TripPlannerDebugLog.userLabel(sessionManager.userId))"
            )
            TripPlannerDebugLog.message(
                "Planner screen task started trips=\(store.trips.count) pendingInbox=\(sharedTripInbox.notifications.count)"
            )
            TripPlannerDebugLog.probe(
                "TripPlannerView.task.before_initial_load",
                "duration=\(TripPlannerDebugLog.durationText(since: loadStart)) trips=\(store.trips.count)"
            )
            async let tripRefresh: Void = store.loadInitialTripsIfNeeded()
            Task {
                await loadCurrentUserSnapshot()
            }
            await tripRefresh

            TripPlannerDebugLog.message(
                "Planner screen task finished duration=\(TripPlannerDebugLog.durationText(since: loadStart)) trips=\(store.trips.count)"
            )
        }
        .task(id: ownerPreloadKey) {
            guard preparedUserId == sessionManager.userId else { return }
            TripPlannerDebugLog.probe("TripPlannerView.owner_preload_task.enter", ownerPreloadKey)
            await preloadTripOwnerProfiles()
        }
        .onAppear {
            TripPlannerDebugLog.probe(
                "TripPlannerView.onAppear",
                "trips=\(store.trips.count) pendingInbox=\(sharedTripInbox.notifications.count)"
            )
        }
        .navigationDestination(item: $selectedTripForDetail) { selectedTrip in
            TripPlannerLazyDestination {
                TripPlannerDebugProbeView(
                    "TripPlannerView.trip_detail.lazy_destination_body",
                    TripPlannerDebugLog.tripLabel(selectedTrip)
                )
                tripDetailDestination(for: selectedTrip)
            }
        }
        .navigationDestination(item: $selectedCountryForDetail) { country in
            CountryDetailView(country: country)
        }
    }

    @MainActor
    private func loadCurrentUserSnapshot() async {
        let loadStart = Date().timeIntervalSinceReferenceDate
        let requestID = String(UUID().uuidString.prefix(8))
        TripPlannerDebugLog.message("Current user snapshot load.start request=\(requestID)")
        guard let userId = sessionManager.userId else {
            currentUserSnapshot = nil
            TripPlannerDebugLog.message("Current user snapshot load.no_user request=\(requestID) duration=\(TripPlannerDebugLog.durationText(since: loadStart))")
            return
        }
        TripPlannerDebugLog.message(
            "Current user snapshot load.user request=\(requestID) user=\(TripPlannerDebugLog.userLabel(userId)) duration=\(TripPlannerDebugLog.durationText(since: loadStart))"
        )

        if let cachedProfile = profileService.memoryCachedProfile(userId: userId) {
            currentUserSnapshot = TripPlannerFriendSnapshot(
                id: cachedProfile.id,
                displayName: cachedProfile.tripDisplayName,
                username: cachedProfile.username,
                avatarURL: cachedProfile.avatarUrl
            )
            TripPlannerDebugLog.message(
                "Current user snapshot memory.hit request=\(requestID) duration=\(TripPlannerDebugLog.durationText(since: loadStart)) user=\(TripPlannerDebugLog.userLabel(userId)) avatar=\(cachedProfile.avatarUrl == nil ? "nil" : "app")"
            )
            return
        }
        TripPlannerDebugLog.message(
            "Current user snapshot memory.miss request=\(requestID) duration=\(TripPlannerDebugLog.durationText(since: loadStart)) user=\(TripPlannerDebugLog.userLabel(userId))"
        )

        let avatarCacheStart = Date().timeIntervalSinceReferenceDate
        TripPlannerDebugLog.message(
            "Current user snapshot avatar_cache.start request=\(requestID) user=\(TripPlannerDebugLog.userLabel(userId))"
        )
        if let avatarSnapshot = await profileService.cachedAvatarSnapshot(userId: userId) {
            guard sessionManager.userId == userId else {
                TripPlannerDebugLog.message(
                    "Current user snapshot avatar_cache.stale request=\(requestID) duration=\(TripPlannerDebugLog.durationText(since: avatarCacheStart)) user=\(TripPlannerDebugLog.userLabel(userId))"
                )
                return
            }
            currentUserSnapshot = TripPlannerFriendSnapshot(
                id: avatarSnapshot.id,
                displayName: avatarSnapshot.displayName,
                username: avatarSnapshot.username,
                avatarURL: avatarSnapshot.avatarUrl
            )
            TripPlannerDebugLog.message(
                "Current user snapshot avatar_cache.hit request=\(requestID) duration=\(TripPlannerDebugLog.durationText(since: avatarCacheStart)) total=\(TripPlannerDebugLog.durationText(since: loadStart)) user=\(TripPlannerDebugLog.userLabel(userId)) avatar=\(avatarSnapshot.avatarUrl == nil ? "nil" : "app")"
            )
        } else {
            TripPlannerDebugLog.message(
                "Current user snapshot avatar_cache.miss request=\(requestID) duration=\(TripPlannerDebugLog.durationText(since: avatarCacheStart)) user=\(TripPlannerDebugLog.userLabel(userId))"
            )
        }

        if currentUserSnapshot?.avatarURL == nil, let authSnapshot = currentUserAuthSnapshot(userId: userId) {
            currentUserSnapshot = authSnapshot
            TripPlannerDebugLog.message(
                "Current user snapshot auth.seed request=\(requestID) duration=\(TripPlannerDebugLog.durationText(since: loadStart)) user=\(TripPlannerDebugLog.userLabel(userId)) avatar=\(authSnapshot.avatarURL == nil ? "nil" : "auth")"
            )
        } else if currentUserSnapshot?.avatarURL != nil {
            TripPlannerDebugLog.message(
                "Current user snapshot auth.skip request=\(requestID) reason=app_avatar_already_available duration=\(TripPlannerDebugLog.durationText(since: loadStart)) user=\(TripPlannerDebugLog.userLabel(userId))"
            )
        } else {
            TripPlannerDebugLog.message(
                "Current user snapshot auth.unavailable request=\(requestID) duration=\(TripPlannerDebugLog.durationText(since: loadStart)) user=\(TripPlannerDebugLog.userLabel(userId))"
            )
        }

        if currentUserSnapshot != nil {
            TripPlannerDebugLog.message(
                "Current user snapshot lightweight.done request=\(requestID) reason=seed_available total=\(TripPlannerDebugLog.durationText(since: loadStart)) user=\(TripPlannerDebugLog.userLabel(userId))"
            )
            return
        }

        let fetchStart = Date().timeIntervalSinceReferenceDate
        TripPlannerDebugLog.message(
            "Current user snapshot avatar_snapshot_fetch.start request=\(requestID) user=\(TripPlannerDebugLog.userLabel(userId))"
        )
        do {
            let snapshot = try await profileService.fetchAvatarSnapshot(userId: userId, useCache: true)
            guard sessionManager.userId == userId else {
                TripPlannerDebugLog.message(
                    "Current user snapshot avatar_snapshot_fetch.stale request=\(requestID) duration=\(TripPlannerDebugLog.durationText(since: fetchStart)) user=\(TripPlannerDebugLog.userLabel(userId))"
                )
                return
            }
            TripPlannerDebugLog.message(
                "Current user snapshot avatar_snapshot_fetch.success request=\(requestID) duration=\(TripPlannerDebugLog.durationText(since: fetchStart)) user=\(TripPlannerDebugLog.userLabel(userId)) avatar=\(snapshot.avatarUrl == nil ? "nil" : "app")"
            )
            currentUserSnapshot = TripPlannerFriendSnapshot(
                id: snapshot.id,
                displayName: snapshot.displayName,
                username: snapshot.username,
                avatarURL: snapshot.avatarUrl
            )
            TripPlannerDebugLog.message(
                "Current user snapshot avatar_snapshot_assign.end request=\(requestID) total=\(TripPlannerDebugLog.durationText(since: loadStart)) user=\(TripPlannerDebugLog.userLabel(userId)) avatar=\(snapshot.avatarUrl == nil ? "nil" : "app")"
            )
        } catch {
            TripPlannerDebugLog.message(
                "Current user snapshot avatar_snapshot_fetch.failed request=\(requestID) duration=\(TripPlannerDebugLog.durationText(since: fetchStart)) total=\(TripPlannerDebugLog.durationText(since: loadStart)) user=\(TripPlannerDebugLog.userLabel(userId)) error=\(SocialFeedDebug.describe(error))"
            )
        }
    }

    private func currentUserAuthSnapshot(userId: UUID) -> TripPlannerFriendSnapshot? {
        TripPlannerFriendSnapshot.currentAuthUserSnapshot(userId: userId)
    }

    @MainActor
    private func preloadTripOwnerProfiles() async {
        let preloadStart = Date().timeIntervalSinceReferenceDate
        let ownerTargets = store.trips.compactMap { trip -> (tripId: UUID, ownerId: UUID, embeddedSnapshot: TripPlannerFriendSnapshot?)? in
            guard let ownerId = trip.ownerId,
                  ownerId != sessionManager.userId,
                  !trip.friends.contains(where: { $0.id == ownerId }) else {
                return nil
            }
            return (trip.id, ownerId, trip.effectiveOwnerSnapshot)
        }
        let uniqueOwnerCount = Set(ownerTargets.map(\.ownerId)).count

        TripPlannerDebugLog.message(
            "Owner preload started totalTrips=\(store.trips.count) ownerTargets=\(ownerTargets.count) uniqueOwners=\(uniqueOwnerCount)"
        )

        var nextSnapshots: [UUID: TripPlannerFriendSnapshot] = [:]
        var uncachedTripIDsByOwnerID: [UUID: [UUID]] = [:]
        TripPlannerDebugLog.probe("TripPlannerView.owner_preload.cache_scan.start")

        for target in ownerTargets {
            if let embeddedSnapshot = target.embeddedSnapshot {
                TripPlannerDebugLog.probe(
                    "TripPlannerView.owner_preload.embedded_snapshot",
                    "trip=\(target.tripId.uuidString) owner=\(TripPlannerDebugLog.userLabel(target.ownerId))"
                )
                nextSnapshots[target.tripId] = embeddedSnapshot
            } else if let cachedOwner = profileService.memoryCachedProfile(userId: target.ownerId) {
                TripPlannerDebugLog.probe(
                    "TripPlannerView.owner_preload.cached_profile",
                    "trip=\(target.tripId.uuidString) owner=\(TripPlannerDebugLog.userLabel(target.ownerId))"
                )
                let snapshot = TripPlannerFriendSnapshot(
                    id: cachedOwner.id,
                    displayName: cachedOwner.tripDisplayName,
                    username: cachedOwner.username,
                    avatarURL: cachedOwner.avatarUrl
                )
                nextSnapshots[target.tripId] = snapshot
                store.cacheOwnerSnapshot(snapshot, forTripID: target.tripId)
            } else {
                TripPlannerDebugLog.probe(
                    "TripPlannerView.owner_preload.uncached_owner",
                    "trip=\(target.tripId.uuidString) owner=\(TripPlannerDebugLog.userLabel(target.ownerId))"
                )
                uncachedTripIDsByOwnerID[target.ownerId, default: []].append(target.tripId)
            }
        }
        TripPlannerDebugLog.probe(
            "TripPlannerView.owner_preload.cache_scan.end",
            "resolved=\(nextSnapshots.count) uncachedOwners=\(uncachedTripIDsByOwnerID.count) duration=\(TripPlannerDebugLog.durationText(since: preloadStart))"
        )

        ownerSnapshotsByTripID = nextSnapshots

        guard !uncachedTripIDsByOwnerID.isEmpty else {
            TripPlannerDebugLog.message(
                "Owner preload finished without remote fetch duration=\(TripPlannerDebugLog.durationText(since: preloadStart)) resolved=\(nextSnapshots.count)"
            )
            return
        }

        TripPlannerDebugLog.message(
            "Owner preload fetching remotely uncachedOwners=\(uncachedTripIDsByOwnerID.count) cachedResolved=\(nextSnapshots.count)"
        )

        await withTaskGroup(of: (UUID, TripPlannerFriendSnapshot?, [UUID]).self) { group in
            for (ownerId, tripIDs) in uncachedTripIDsByOwnerID {
                group.addTask {
                    let fetchStart = Date().timeIntervalSinceReferenceDate
                    let fetchedOwner = try? await profileService.fetchAvatarSnapshot(userId: ownerId, useCache: true)
                    let snapshot: TripPlannerFriendSnapshot?
                    if let fetchedOwner {
                        snapshot = await MainActor.run {
                            TripPlannerFriendSnapshot(
                                id: fetchedOwner.id,
                                displayName: fetchedOwner.displayName,
                                username: fetchedOwner.username,
                                avatarURL: fetchedOwner.avatarUrl
                            )
                        }
                        TripPlannerDebugLog.message(
                            "Owner profile fetched owner=\(fetchedOwner.username) tripCount=\(tripIDs.count) duration=\(TripPlannerDebugLog.durationText(since: fetchStart))"
                        )
                    } else {
                        snapshot = nil
                        TripPlannerDebugLog.message(
                            "Owner profile fetch failed ownerId=\(ownerId.uuidString) tripCount=\(tripIDs.count) duration=\(TripPlannerDebugLog.durationText(since: fetchStart))"
                        )
                    }
                    return (ownerId, snapshot, tripIDs)
                }
            }

            for await (_, snapshot, tripIDs) in group {
                guard let snapshot else { continue }
                for tripId in tripIDs {
                    ownerSnapshotsByTripID[tripId] = snapshot
                    store.cacheOwnerSnapshot(snapshot, forTripID: tripId)
                }
            }
        }

        TripPlannerDebugLog.message(
            "Owner preload finished duration=\(TripPlannerDebugLog.durationText(since: preloadStart)) resolved=\(ownerSnapshotsByTripID.count)"
        )
    }

    private static func seededCurrentUserSnapshot(profileService: ProfileService) -> TripPlannerFriendSnapshot? {
        guard let currentUserId = SupabaseManager.shared.currentUserId else {
            return nil
        }

        if let cachedProfile = profileService.memoryCachedProfile(userId: currentUserId) {
            return TripPlannerFriendSnapshot(
                id: cachedProfile.id,
                displayName: cachedProfile.tripDisplayName,
                username: cachedProfile.username,
                avatarURL: cachedProfile.avatarUrl
            )
        }

        if let avatarSnapshot = profileService.cachedAvatarSnapshotIfAvailable(userId: currentUserId) {
            return TripPlannerFriendSnapshot(
                id: avatarSnapshot.id,
                displayName: avatarSnapshot.displayName,
                username: avatarSnapshot.username,
                avatarURL: avatarSnapshot.avatarUrl
            )
        }

        return TripPlannerFriendSnapshot.currentAuthUserSnapshot(userId: currentUserId)
            ?? TripPlannerFriendSnapshot.currentUserFallback(userId: currentUserId)
    }

    @ViewBuilder
    private func tripDetailDestination(for trip: TripPlannerTrip) -> some View {
        TripPlannerDetailView(
            trip: trip,
            onSave: { updatedTrip in
                store.upsert(updatedTrip)
            },
            onDelete: { choice in
                store.delete(id: trip.id, scope: choice.storeScope)
            },
            onAddToCalendar: { selectedTrip in
                Task {
                    await openCalendar(for: selectedTrip)
                }
            }
        )
        .task {
            sharedTripInbox.markSeen(tripId: trip.id)
        }
    }

    @MainActor
    private func openCalendar(for trip: TripPlannerTrip) async {
        guard let startDate = trip.startDate,
              let endDate = trip.endDate else {
            calendarError = String(localized: "trip_planner.calendar_error_missing_dates")
            return
        }

        let store = EKEventStore()

        do {
            let granted = try await store.requestFullAccessToEvents()
            guard granted else {
                calendarError = String(localized: "trip_planner.calendar_error_denied")
                return
            }

            let event = EKEvent(eventStore: store)
            event.calendar = store.defaultCalendarForNewEvents
            event.title = trip.title
            event.isAllDay = true
            event.startDate = Calendar.current.startOfDay(for: startDate)
            event.endDate = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: endDate)) ?? endDate

            let travelerNames = calendarTravelerDisplayNames(for: trip)
            let noteParts = [
                trip.notes.isEmpty ? nil : trip.notes,
                trip.countryNames.isEmpty ? nil : String(
                    format: String(localized: "trip_planner.calendar_notes_countries"),
                    locale: AppDisplayLocale.current,
                    trip.countryNames.joined(separator: ", ")
                ),
                travelerNames.isEmpty ? nil : String(
                    format: String(localized: "trip_planner.calendar_notes_friends"),
                    locale: AppDisplayLocale.current,
                    travelerNames.joined(separator: ", ")
                )
            ].compactMap { $0 }
            event.notes = noteParts.joined(separator: "\n")

            calendarDraft = TripPlannerCalendarDraft(store: store, event: event)
        } catch {
            calendarError = error.localizedDescription.isEmpty
                ? String(localized: "trip_planner.calendar_error_generic")
                : error.localizedDescription
        }
    }

    private func calendarTravelerDisplayNames(for trip: TripPlannerTrip) -> [String] {
        var names = trip.travelerDisplayNames

        if let ownerId = trip.ownerId,
           ownerId != sessionManager.userId,
           !trip.friends.contains(where: { $0.id == ownerId }),
           let ownerName = trip.effectiveOwnerSnapshot?.displayName
            ?? ProfileService(supabase: SupabaseManager.shared).memoryCachedProfile(userId: ownerId)?.tripDisplayName {
            names.insert(ownerName, at: 0)
        }

        var seen = Set<String>()
        return names.filter { rawName in
            let normalized = rawName
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: AppDisplayLocale.current)
            guard !normalized.isEmpty else { return false }
            return seen.insert(normalized).inserted
        }
    }
}

private struct TripPlannerComposerView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var sessionManager: SessionManager
    @EnvironmentObject private var bucketListStore: BucketListStore

    let onSave: (TripPlannerTrip) -> Void
    var existingTrip: TripPlannerTrip? = nil

    @State private var countries: [Country] = []
    @State private var bucketCountryIds: Set<String> = []
    @State private var selectedCountryIds: Set<String> = []
    @State private var friends: [Profile] = []
    @State private var selectedFriendIds: Set<UUID> = []
    @State private var friendBucketLists: [UUID: Set<String>] = [:]

    @State private var title = ""
    @State private var notes = ""
    @State private var searchText = ""
    @State private var includeDates = true
    @State private var includeFriends = false
    @State private var startDate = Date()
    @State private var endDate = Calendar.current.date(byAdding: .day, value: 7, to: Date()) ?? Date()

    @State private var isLoading = true
    @State private var isLoadingShared = false
    @State private var calendarDraft: TripPlannerCalendarDraft?
    @State private var calendarError: String?
    @State private var friendsError: String?
    @State private var showingAllFriends = false
    @State private var showingBucketCountries = false
    @StateObject private var usernameSearch = TripPlannerUsernameSearchController()

    private let friendService = FriendService()
    private let supabase = SupabaseManager.shared
    private let profileService = ProfileService(supabase: SupabaseManager.shared)

    init(
        existingTrip: TripPlannerTrip? = nil,
        onSave: @escaping (TripPlannerTrip) -> Void
    ) {
        self.onSave = onSave
        self.existingTrip = existingTrip
        _title = State(initialValue: existingTrip?.title ?? "")
        _notes = State(initialValue: existingTrip?.notes ?? "")
        _selectedCountryIds = State(initialValue: Set(existingTrip?.countryIds ?? []))
        _selectedFriendIds = State(initialValue: Set(existingTrip?.friendIds ?? []))
        _includeDates = State(initialValue: existingTrip?.startDate != nil || existingTrip?.endDate != nil)
        _includeFriends = State(initialValue: !(existingTrip?.friendIds.isEmpty ?? true))
        _startDate = State(initialValue: existingTrip?.startDate ?? Date())
        _endDate = State(initialValue: existingTrip?.endDate ?? Calendar.current.date(byAdding: .day, value: 7, to: Date()) ?? Date())
    }

    private var rankedFriends: [Profile] {
        friends.sorted { lhs, rhs in
            let lhsSelected = selectedFriendIds.contains(lhs.id)
            let rhsSelected = selectedFriendIds.contains(rhs.id)
            if lhsSelected != rhsSelected {
                return lhsSelected && !rhsSelected
            }

            let lhsCount = mutualBucketCount(for: lhs.id)
            let rhsCount = mutualBucketCount(for: rhs.id)
            if lhsCount != rhsCount {
                return lhsCount > rhsCount
            }

            return displayName(for: lhs).localizedCaseInsensitiveCompare(displayName(for: rhs)) == .orderedAscending
        }
    }

    private var selectedFriends: [Profile] {
        friends.filter { selectedFriendIds.contains($0.id) }
    }

    private var friendPreview: [Profile] {
        Array(rankedFriends.prefix(3))
    }

    private var sharedCountryIds: Set<String> {
        guard includeFriends, !selectedFriendIds.isEmpty else { return [] }

        var intersection = bucketCountryIds
        for friendId in selectedFriendIds {
            guard let friendBuckets = friendBucketLists[friendId] else { return [] }
            intersection.formIntersection(friendBuckets)
        }
        return intersection
    }

    private var sharedCountries: [Country] {
        countries
            .filter { sharedCountryIds.contains($0.id) && !selectedCountryIds.contains($0.id) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private var countryBucketMatchCounts: [String: Int] {
        var counts: [String: Int] = [:]

        for countryId in bucketCountryIds {
            counts[countryId, default: 0] += 1
        }

        for friendId in selectedFriendIds {
            for countryId in friendBucketLists[friendId] ?? [] {
                counts[countryId, default: 0] += 1
            }
        }

        return counts
    }

    private var countryPickerSections: [TripPlannerCountryPickerSection] {
        let groupSize = selectedFriendIds.count + 1
        let unselectedCountries = countries.filter { !selectedCountryIds.contains($0.id) }
        var sections: [TripPlannerCountryPickerSection] = []

        if !selectedCountries.isEmpty {
            sections.append(
                TripPlannerCountryPickerSection(
                    title: String(localized: "trip_planner.country_picker.already_in_trip"),
                    countries: selectedCountries
                )
            )
        }

        if groupSize > 1 {
            let mutualCountries = unselectedCountries
                .filter { countryBucketMatchCounts[$0.id, default: 0] == groupSize }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

            if !mutualCountries.isEmpty {
                sections.append(
                    TripPlannerCountryPickerSection(
                        title: String(localized: "trip_planner.country_picker.everyones_bucket"),
                        countries: mutualCountries
                    )
                )
            }
        }

        if groupSize > 2 {
            for matchCount in stride(from: groupSize - 1, through: 2, by: -1) {
                let matchingCountries = unselectedCountries
                    .filter { countryBucketMatchCounts[$0.id, default: 0] == matchCount }
                    .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

                if !matchingCountries.isEmpty {
                    sections.append(
                        TripPlannerCountryPickerSection(
                            title: String(
                                format: String(localized: "trip_planner.country_picker.match_count_format"),
                                locale: AppDisplayLocale.current,
                                matchCount,
                                groupSize
                            ),
                            countries: matchingCountries
                        )
                    )
                }
            }
        }

        let oneBucketCountries = unselectedCountries
            .filter { countryBucketMatchCounts[$0.id, default: 0] == 1 }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if !oneBucketCountries.isEmpty {
            sections.append(
                TripPlannerCountryPickerSection(
                    title: groupSize > 1 ? String(localized: "trip_planner.country_picker.one_person_bucket") : String(localized: "trip_planner.country_picker.from_your_bucket"),
                    countries: oneBucketCountries
                )
            )
        }

        let otherCountries = unselectedCountries
            .filter { countryBucketMatchCounts[$0.id, default: 0] == 0 }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if !otherCountries.isEmpty {
            sections.append(
                TripPlannerCountryPickerSection(
                    title: String(localized: "trip_planner.country_picker.all_other_countries"),
                    countries: otherCountries
                )
            )
        }

        return sections
    }

    private var selectedCountries: [Country] {
        countries
            .filter { selectedCountryIds.contains($0.id) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private var canSave: Bool {
        !selectedCountryIds.isEmpty
            || !selectedFriendIds.isEmpty
            || !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        ZStack {
            Theme.pageBackground("travel2")
                .ignoresSafeArea()

            VStack(spacing: 0) {
                Theme.titleBanner(String(localized: "trip_planner.create_trip_title"))

                if isLoading {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("trip_planner.loading")
                            .font(.subheadline)
                            .foregroundStyle(.black)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        VStack(spacing: 18) {
                            TripPlannerSectionCard(
                                title: String(localized: "trip_planner.basics.title"),
                                subtitle: String(localized: "trip_planner.basics.subtitle")
                            ) {
                                VStack(alignment: .leading, spacing: 14) {
                                    TripPlannerTextInput(
                                        title: String(localized: "trip_planner.trip_name"),
                                        text: $title,
                                        placeholder: String(localized: "trip_planner.trip_name_placeholder")
                                    )

                                    TripPlannerTextInput(
                                        title: String(localized: "trip_planner.notes"),
                                        text: $notes,
                                        placeholder: String(localized: "trip_planner.notes_placeholder"),
                                        axis: .vertical
                                    )

                                    Toggle("trip_planner.add_tentative_dates", isOn: $includeDates)
                                        .tint(.black)

                                    if includeDates {
                                        DatePicker("trip_planner.start", selection: $startDate, displayedComponents: .date)
                                            .tint(.black)

                                        DatePicker("trip_planner.end", selection: $endDate, in: startDate..., displayedComponents: .date)
                                            .tint(.black)

                                        Button {
                                            Task {
                                                await openDraftCalendar()
                                            }
                                        } label: {
                                            Label("trip_planner.preview_calendar", systemImage: "calendar.badge.plus")
                                                .font(.system(size: 14, weight: .semibold))
                                                .foregroundStyle(.black)
                                                .frame(maxWidth: .infinity)
                                                .padding(.vertical, 12)
                                                .background(
                                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                                        .fill(Color.white.opacity(0.82))
                                                )
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }

                            TripPlannerSectionCard(
                                title: String(localized: "trip_planner.whos_going.title"),
                                subtitle: String(localized: "trip_planner.whos_going.subtitle")
                            ) {
                                VStack(alignment: .leading, spacing: 14) {
                                    Toggle("trip_planner.plan_with_friends", isOn: $includeFriends)
                                        .tint(.black)

                                    if includeFriends {
                                        if !sessionManager.isAuthenticated {
                                            TripPlannerInfoCard(
                                                text: String(localized: "trip_planner.friend_matching_locked"),
                                                systemImage: "lock.fill"
                                            )
                                        } else if let friendsError {
                                            TripPlannerInfoCard(
                                                text: friendsError,
                                                systemImage: "exclamationmark.triangle.fill"
                                            )
                                        } else if friends.isEmpty {
                                            TripPlannerInfoCard(
                                                text: String(localized: "trip_planner.no_friends_yet"),
                                                systemImage: "person.2.slash"
                                            )
                                        } else {
                                            HStack {
                                                Text("trip_planner.travel_friends")
                                                    .font(.system(size: 15, weight: .bold))
                                                    .foregroundStyle(.black)

                                                Spacer()

                                                if rankedFriends.count > 3 {
                                                    Button("trip_planner.see_more") {
                                                        showingAllFriends = true
                                                    }
                                                    .font(.system(size: 13, weight: .bold))
                                                    .foregroundStyle(.black)
                                                }
                                            }

                                            LazyVStack(spacing: 10) {
                                                ForEach(friendPreview) { friend in
                                                    Button {
                                                        toggleFriend(friend.id)
                                                    } label: {
                                                        TripPlannerFriendRow(
                                                            profile: friend,
                                                            isSelected: selectedFriendIds.contains(friend.id),
                                                            displayName: displayName(for: friend),
                                                            mutualBucketCount: mutualBucketCount(for: friend.id)
                                                        )
                                                    }
                                                    .buttonStyle(.plain)
                                                }
                                            }

                                            if isLoadingShared {
                                                ProgressView("trip_planner.comparing_bucket_lists")
                                                    .tint(.black)
                                            }
                                        }

                                        TripPlannerTextInput(
                                            title: String(localized: "trip_planner.add_by_username"),
                                            text: $usernameSearch.query,
                                            placeholder: "@username"
                                        )

                                        if usernameSearch.isSearching {
                                            ProgressView()
                                                .tint(.black)
                                        } else if !usernameSearch.results.isEmpty {
                                            LazyVStack(spacing: 10) {
                                                ForEach(usernameSearch.results) { profile in
                                                    Button {
                                                        addSearchedUser(profile)
                                                    } label: {
                                                        TripPlannerFriendRow(
                                                            profile: profile,
                                                            isSelected: selectedFriendIds.contains(profile.id),
                                                            displayName: displayName(for: profile),
                                                            mutualBucketCount: mutualBucketCount(for: profile.id)
                                                        )
                                                    }
                                                    .buttonStyle(.plain)
                                                }
                                            }
                                        }
                                    }
                                }
                            }

                            TripPlannerSectionCard(
                                title: String(localized: "trip_planner.countries.title"),
                                subtitle: String(localized: "trip_planner.countries.subtitle")
                            ) {
                                VStack(alignment: .leading, spacing: 14) {
                                    if !selectedCountries.isEmpty {
                                        VStack(alignment: .leading, spacing: 10) {
                                            Text("trip_planner.included_in_trip")
                                                .font(.system(size: 15, weight: .bold))
                                                .foregroundStyle(.black)

                                            TripPlannerChipGrid(
                                                items: selectedCountries.map { country in
                                                    TripPlannerChipItem(
                                                        id: country.id,
                                                        title: "\(country.flagEmoji) \(country.localizedDisplayName)",
                                                        isSelected: true
                                                    )
                                                },
                                                onTap: { item in
                                                    toggleCountry(item.id)
                                                }
                                            )
                                        }
                                    } else {
                                        TripPlannerInfoCard(
                                            text: String(localized: "trip_planner.pick_country_before_save"),
                                            systemImage: "mappin.and.ellipse"
                                        )
                                    }

                                    if !sharedCountries.isEmpty {
                                        VStack(alignment: .leading, spacing: 10) {
                                            HStack {
                                                Text("trip_planner.shared_bucket_matches")
                                                    .font(.system(size: 15, weight: .bold))
                                                    .foregroundStyle(.black)

                                                Spacer()

                                                Button("trip_planner.add_all") {
                                                    selectedCountryIds.formUnion(sharedCountryIds)
                                                }
                                                .font(.system(size: 13, weight: .bold))
                                                .foregroundStyle(.black)
                                            }

                                            TripPlannerChipGrid(
                                                items: sharedCountries.map { country in
                                                    TripPlannerChipItem(
                                                        id: country.id,
                                                        title: "\(country.flagEmoji) \(country.localizedDisplayName)",
                                                        isSelected: false
                                                    )
                                                },
                                                onTap: { item in
                                                    toggleCountry(item.id)
                                                }
                                            )
                                        }
                                    }

                                    Button {
                                        showingBucketCountries = true
                                    } label: {
                                        HStack(spacing: 8) {
                                            Image(systemName: "plus")
                                                .font(.system(size: 12, weight: .bold))

                                            Text("trip_planner.add_more_countries")
                                                .font(.system(size: 14, weight: .bold))
                                        }
                                        .foregroundStyle(.black)
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 12)
                                        .background(
                                            Capsule()
                                                .fill(Color.white.opacity(0.82))
                                        )
                                        .overlay(
                                            Capsule()
                                                .stroke(Color.black.opacity(0.12), lineWidth: 1)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(.horizontal, Theme.pageHorizontalInset)
                        .padding(.top, 18)
                        .padding(.bottom, 100)
                    }
                    .scrollIndicators(.hidden)
                }
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .tripPlannerNavigationChrome {
            Button(String(localized: "common.save")) {
                saveTrip()
            }
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(canSave ? .black : .black.opacity(0.35))
            .disabled(!canSave)
        }
        .sheet(item: $calendarDraft) { draft in
            TripPlannerCalendarSheet(draft: draft)
        }
        .sheet(isPresented: $showingAllFriends) {
            NavigationStack {
                TripPlannerFriendPickerSheet(
                    friends: rankedFriends,
                    selectedIds: selectedFriendIds,
                    displayName: displayName(for:),
                    mutualBucketCount: mutualBucketCount(for:),
                    onToggle: toggleFriend
                )
            }
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showingBucketCountries) {
            NavigationStack {
                TripPlannerCountryPickerSheet(
                    title: String(localized: "trip_planner.add_countries"),
                    sections: countryPickerSections,
                    selectedIds: selectedCountryIds,
                    bucketIds: Set(countryBucketMatchCounts.keys),
                    sharedIds: sharedCountryIds,
                    onTap: toggleCountry
                )
            }
            .presentationDragIndicator(.visible)
        }
        .alert(String(localized: "trip_planner.calendar_access"), isPresented: Binding(
            get: { calendarError != nil },
            set: { newValue in
                if !newValue {
                    calendarError = nil
                }
            }
        )) {
            Button(String(localized: "common.ok"), role: .cancel) {}
        } message: {
            Text(calendarError ?? "")
        }
        .task {
            await loadData()
        }
        .onChange(of: selectedFriendIds) { _, _ in
            Task {
                await loadMissingFriendBuckets()
            }
        }
        .onChange(of: startDate) { _, newValue in
            if endDate < newValue {
                endDate = newValue
            }
        }
        .onChange(of: includeFriends) { _, enabled in
            if !enabled {
                selectedFriendIds.removeAll()
                usernameSearch.reset()
            }
        }
        .onChange(of: usernameSearch.query) { _, _ in
            usernameSearch.scheduleSearch(
                enabled: includeFriends,
                excluding: sessionManager.userId
            )
        }
        .onDisappear {
            usernameSearch.cancel()
        }
    }

    @MainActor
    private func loadData() async {
        if let cached = CountryAPI.loadCachedCountries(), !cached.isEmpty {
            countries = cached
        }

        bucketCountryIds = bucketListStore.ids

        let userId = sessionManager.userId
        async let freshCountriesTask = CountryAPI.refreshCountriesIfNeeded(minInterval: 60)
        async let fetchedBucketIdsTask: Set<String>? = {
            guard let userId else { return nil }
            return try? await profileService.fetchBucketListCountries(userId: userId)
        }()
        async let fetchedFriendsTask: [Profile]? = {
            guard let userId else { return nil }
            return try? await friendService.fetchFriends(for: userId)
        }()

        if userId != nil {
            if let bucketIds = await fetchedBucketIdsTask {
                bucketCountryIds = bucketIds
            }

            if let fetchedFriends = await fetchedFriendsTask {
                friends = fetchedFriends
                friendsError = nil
                await loadFriendBuckets(for: fetchedFriends.map(\.id))
            } else {
                friendsError = String(localized: "trip_planner.friends.load_error")
            }
        }

        if let freshCountries = await freshCountriesTask, !freshCountries.isEmpty {
            countries = freshCountries
        }

        isLoading = false
    }

    @MainActor
    private func loadMissingFriendBuckets() async {
        guard includeFriends, !selectedFriendIds.isEmpty else { return }

        let missing = selectedFriendIds.filter { friendBucketLists[$0] == nil }
        guard !missing.isEmpty else { return }

        isLoadingShared = true
        defer { isLoadingShared = false }

        await loadFriendBuckets(for: Array(missing))
    }

    private func displayName(for profile: Profile) -> String {
        profile.tripDisplayName
    }

    private func mutualBucketCount(for friendId: UUID) -> Int {
        bucketCountryIds.intersection(friendBucketLists[friendId] ?? []).count
    }

    @MainActor
    private func loadFriendBuckets(for friendIds: [UUID]) async {
        let uncachedFriendIds = friendIds.filter { friendBucketLists[$0] == nil }
        guard !uncachedFriendIds.isEmpty else { return }

        let fetchedBuckets = await withTaskGroup(of: (UUID, Set<String>).self, returning: [(UUID, Set<String>)].self) { group in
            for friendId in uncachedFriendIds {
                group.addTask {
                    let bucketIds = (try? await profileService.fetchBucketListCountries(userId: friendId)) ?? []
                    return (friendId, bucketIds)
                }
            }

            var results: [(UUID, Set<String>)] = []
            for await result in group {
                results.append(result)
            }
            return results
        }

        for (friendId, bucketIds) in fetchedBuckets {
            friendBucketLists[friendId] = bucketIds
        }
    }

    private func toggleCountry(_ id: String) {
        if selectedCountryIds.contains(id) {
            selectedCountryIds.remove(id)
        } else {
            selectedCountryIds.insert(id)
        }
    }

    private func toggleFriend(_ id: UUID) {
        if selectedFriendIds.contains(id) {
            selectedFriendIds.remove(id)
        } else {
            selectedFriendIds.insert(id)
        }
    }

    @MainActor
    private func addSearchedUser(_ profile: Profile) {
        if !friends.contains(where: { $0.id == profile.id }) {
            friends.append(profile)
        }
        selectedFriendIds.insert(profile.id)
        usernameSearch.reset()
        TripPlannerDebugLog.message(
            "Added searched user @\(profile.username) [\(profile.id.uuidString)] to draft trip for actor=\(TripPlannerDebugLog.userLabel(sessionManager.userId))"
        )
    }

    private func resolvedTripTitle() -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }

        if let firstCountry = selectedCountries.first {
            return String(format: String(localized: "trip_planner.generated_title_format"), locale: AppDisplayLocale.current, firstCountry.localizedDisplayName)
        }

        return String(localized: "trip_planner.new_trip")
    }

    @MainActor
    private func openDraftCalendar() async {
        let store = EKEventStore()

        do {
            let granted = try await store.requestFullAccessToEvents()
            guard granted else {
                calendarError = String(localized: "trip_planner.calendar_error_denied")
                return
            }

            let event = EKEvent(eventStore: store)
            event.calendar = store.defaultCalendarForNewEvents
            event.title = resolvedTripTitle()
            event.isAllDay = true
            event.startDate = Calendar.current.startOfDay(for: startDate)
            event.endDate = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: endDate)) ?? endDate
            event.notes = notes
            calendarDraft = TripPlannerCalendarDraft(store: store, event: event)
        } catch {
            calendarError = error.localizedDescription
        }
    }

    private func saveTrip() {
        let trip = TripPlannerTrip(
            id: existingTrip?.id ?? UUID(),
            createdAt: existingTrip?.createdAt ?? Date(),
            title: resolvedTripTitle(),
            notes: notes.trimmingCharacters(in: .whitespacesAndNewlines),
            startDate: includeDates ? startDate : nil,
            endDate: includeDates ? endDate : nil,
            countryIds: selectedCountries.map(\.id),
            countryNames: selectedCountries.map(\.name),
            friendIds: selectedFriends.map(\.id),
            friendNames: selectedFriends.map(displayName),
            friends: selectedFriends.map(friendSnapshot),
            ownerId: existingTrip?.ownerId,
            ownerSnapshot: existingTrip?.effectiveOwnerSnapshot,
            plannerCurrencyCode: existingTrip?.plannerCurrencyCode ?? CurrencyPreferenceStore.persistedDefaultCurrencyCode(),
            availability: selectedFriends.isEmpty ? [] : (existingTrip?.availability ?? defaultAvailability()),
            dayPlans: TripPlannerDayPlanBuilder.syncedDayPlans(
                existingPlans: existingTrip?.dayPlans ?? [],
                startDate: includeDates ? startDate : nil,
                endDate: includeDates ? endDate : nil,
                countries: selectedCountries.map { ($0.id, $0.name) }
            ),
            overallChecklistItems: existingTrip?.overallChecklistItems ?? [],
            packingProgressEntries: existingTrip?.packingProgressEntries ?? [],
            expenses: existingTrip?.expenses ?? []
        )

        TripPlannerDebugLog.message(
            """
            Composer save prepared trip \(TripPlannerDebugLog.tripLabel(trip))
            actor=\(TripPlannerDebugLog.userLabel(sessionManager.userId))
            usernames=[\(trip.friends.map(\.username).joined(separator: ", "))]
            participantIds=[\(TripPlannerDebugLog.participantLabels(for: trip.participantIDs(including: sessionManager.userId)))]
            """
        )

        onSave(trip)
        dismiss()
    }

    private func friendSnapshot(for profile: Profile) -> TripPlannerFriendSnapshot {
        TripPlannerFriendSnapshot(
            id: profile.id,
            displayName: displayName(for: profile),
            username: profile.username,
            avatarURL: profile.avatarUrl
        )
    }

    private func defaultAvailability() -> [TripPlannerAvailabilityProposal] {
        guard includeDates else { return [] }
        let currentUserId = sessionManager.userId ?? supabase.currentUserId
        let currentProfile = currentUserId.flatMap { profileService.memoryCachedProfile(userId: $0) }
        return [
            TripPlannerAvailabilityProposal(
                id: UUID(),
                participantId: currentUserId?.uuidString ?? "self",
                participantName: currentProfile?.tripDisplayName ?? String(localized: "trip_planner.you"),
                participantUsername: currentProfile?.username,
                participantAvatarURL: currentProfile?.avatarUrl,
                kind: .exactDates,
                startDate: startDate,
                endDate: endDate
            )
        ]
    }
}

private struct TripPlannerChecklistPresentation {
    let trip: TripPlannerTrip
    let actorId: UUID?
    let actorName: String
    let countries: [Country]
    let groupVisaNeeds: [TripPlannerTravelerVisaNeed]
    let saveAction: TripPlannerTripSaveAction
}

// Keep pushed checklist destinations on stable snapshot data and reference-stable
// actions. Building them from live parent state plus fresh closures caused SwiftUI
// to churn the active navigation stack and repeatedly recreate "What to pack".
private final class TripPlannerTripSaveAction {
    let handler: (TripPlannerTrip) -> Void

    init(handler: @escaping (TripPlannerTrip) -> Void) {
        self.handler = handler
    }
}

private struct TripPlannerPackingDraft {
    let item: TripPlannerChecklistItem
    let progressEntries: [TripPlannerPackingProgress]
}

private final class TripPlannerPackingCommitAction {
    let handler: (TripPlannerPackingDraft) -> Void

    init(handler: @escaping (TripPlannerPackingDraft) -> Void) {
        self.handler = handler
    }
}

private struct TripPlannerDetailView: View {
    @EnvironmentObject private var sessionManager: SessionManager
    @EnvironmentObject private var currencyPreferenceStore: CurrencyPreferenceStore

    @State private var trip: TripPlannerTrip
    let onSave: (TripPlannerTrip) -> Void
    let onDelete: (TripPlannerDeleteChoice) -> Void
    let onAddToCalendar: (TripPlannerTrip) -> Void

    @State private var resolvedFriends: [TripPlannerFriendSnapshot]
    @State private var isLoadingFriendProfiles = false
    @State private var resolvedCountries: [Country] = []
    @State private var currentUserSnapshot: TripPlannerFriendSnapshot?
    @State private var ownerSnapshot: TripPlannerFriendSnapshot?
    @State private var currentPassportPreferences: PassportPreferences = .empty
    @State private var travelerPassportPreferences: [UUID: PassportPreferences] = [:]
    @State private var travelerProfiles: [UUID: Profile] = [:]
    @State private var groupLanguageScoresByCountry: [String: Int] = [:]
    @State private var groupVisaNeeds: [TripPlannerTravelerVisaNeed] = []
    @State private var showingDeleteOptions = false
    @State private var pendingDeleteChoice: TripPlannerDeleteChoice?
    @State private var checklistPresentation: TripPlannerChecklistPresentation?
    @State private var isShowingChecklistEditor = false
    @State private var selectedCountryForDetail: Country?

    private let profileService = ProfileService(supabase: SupabaseManager.shared)
    private let visaStore = VisaRequirementsStore.shared
    private let scoreWeightsStore = ScoreWeightsStore()

    init(
        trip: TripPlannerTrip,
        onSave: @escaping (TripPlannerTrip) -> Void,
        onDelete: @escaping (TripPlannerDeleteChoice) -> Void,
        onAddToCalendar: @escaping (TripPlannerTrip) -> Void
    ) {
        let profileService = ProfileService(supabase: SupabaseManager.shared)
        let currentUserSnapshot = Self.seededCurrentUserSnapshot(profileService: profileService)

        let ownerSnapshot: TripPlannerFriendSnapshot?
        if let ownerId = trip.ownerId,
           ownerId != SupabaseManager.shared.currentUserId,
           let embeddedOwnerSnapshot = trip.effectiveOwnerSnapshot {
            ownerSnapshot = embeddedOwnerSnapshot
        } else if let ownerId = trip.ownerId,
                  ownerId != SupabaseManager.shared.currentUserId,
                  let cachedOwner = profileService.memoryCachedProfile(userId: ownerId) {
            ownerSnapshot = TripPlannerFriendSnapshot(
                id: cachedOwner.id,
                displayName: cachedOwner.tripDisplayName,
                username: cachedOwner.username,
                avatarURL: cachedOwner.avatarUrl
            )
        } else {
            ownerSnapshot = nil
        }

        _trip = State(initialValue: trip)
        self.onSave = onSave
        self.onDelete = onDelete
        self.onAddToCalendar = onAddToCalendar
        _resolvedFriends = State(initialValue: trip.friends)
        _currentUserSnapshot = State(initialValue: currentUserSnapshot)
        _ownerSnapshot = State(initialValue: ownerSnapshot)
    }

    private var tripContentRefreshKey: String {
        let startInterval = trip.startDate?.timeIntervalSince1970 ?? 0
        let endInterval = trip.endDate?.timeIntervalSince1970 ?? 0
        let countryKey = trip.countryIds.joined(separator: ",")
        let friendKey = trip.friendIds.map(\.uuidString).joined(separator: ",")
        return "\(trip.id.uuidString)|\(startInterval)|\(endInterval)|\(countryKey)|\(friendKey)"
    }

    private func saveTripChanges(_ updatedTrip: TripPlannerTrip) {
        let normalizedTrip = updatedTrip
            .preservingMissingState(from: trip)
            .normalizedForPersistence(currentUser: currentUserSnapshot)
        trip = normalizedTrip
        ownerSnapshot = normalizedTrip.effectiveOwnerSnapshot
        onSave(normalizedTrip)
    }

    private var displayedFriends: [TripPlannerFriendSnapshot] {
        resolvedFriends.isEmpty ? trip.friends : resolvedFriends
    }

    private static func seededCurrentUserSnapshot(profileService: ProfileService) -> TripPlannerFriendSnapshot? {
        guard let currentUserId = SupabaseManager.shared.currentUserId else {
            return nil
        }

        if let cachedProfile = profileService.memoryCachedProfile(userId: currentUserId) {
            return TripPlannerFriendSnapshot(
                id: cachedProfile.id,
                displayName: cachedProfile.tripDisplayName,
                username: cachedProfile.username,
                avatarURL: cachedProfile.avatarUrl
            )
        }

        if let avatarSnapshot = profileService.cachedAvatarSnapshotIfAvailable(userId: currentUserId) {
            return TripPlannerFriendSnapshot(
                id: avatarSnapshot.id,
                displayName: avatarSnapshot.displayName,
                username: avatarSnapshot.username,
                avatarURL: avatarSnapshot.avatarUrl
            )
        }

        return TripPlannerFriendSnapshot.currentAuthUserSnapshot(userId: currentUserId)
            ?? TripPlannerFriendSnapshot.currentUserFallback(userId: currentUserId)
    }

    private var displayedTravelers: [TripPlannerFriendSnapshot] {
        var travelers: [TripPlannerFriendSnapshot] = []

        if let currentUserSnapshot {
            travelers.append(currentUserSnapshot)
        }

        if let ownerSnapshot {
            travelers.append(ownerSnapshot)
        }

        travelers.append(contentsOf: displayedFriends)

        var seen = Set<UUID>()
        return travelers.filter { traveler in
            seen.insert(traveler.id).inserted
        }
    }

    private var displayedCountries: [Country] {
        resolvedCountries.isEmpty ? trip.countryIds.enumerated().map { index, id in
            Country(
                iso2: id,
                name: CountrySelectionFormatter.localizedName(for: id),
                score: nil
            )
        } : resolvedCountries
    }

    private var isDisplayedGroupTrip: Bool {
        displayedTravelers.count > 1
    }

    private var effectiveScoreWeights: ScoreWeights {
        isDisplayedGroupTrip ? .default : scoreWeightsStore.weights
    }

    private var checklistActorName: String {
        if let currentUserSnapshot {
            return currentUserSnapshot.displayName
        }

        if let ownerSnapshot, ownerSnapshot.id == sessionManager.userId {
            return ownerSnapshot.displayName
        }

        return String(localized: "trip_planner.you")
    }

    private var syncedOverallChecklistItems: [TripPlannerChecklistItem] {
        TripPlannerChecklistBuilder.syncedOverallChecklistItems(
            existingItems: trip.overallChecklistItems,
            countries: displayedCountries,
            groupVisaNeeds: groupVisaNeeds
        )
    }

    private var syncedTrip: TripPlannerTrip {
        TripPlannerTrip(
            id: trip.id,
            createdAt: trip.createdAt,
            updatedAt: trip.updatedAt,
            title: trip.title,
            notes: trip.notes,
            startDate: trip.startDate,
            endDate: trip.endDate,
            countryIds: trip.countryIds,
            countryNames: trip.countryNames,
            friendIds: trip.friendIds,
            friendNames: trip.friendNames,
            friends: trip.friends,
            ownerId: trip.ownerId,
            ownerSnapshot: trip.effectiveOwnerSnapshot,
            plannerCurrencyCode: trip.plannerCurrencyCode,
            availability: trip.availability,
            dayPlans: TripPlannerDayPlanBuilder.syncedDayPlans(
                existingPlans: trip.dayPlans,
                startDate: trip.startDate,
                endDate: trip.endDate,
                countries: zip(trip.countryIds, trip.countryNames).map { ($0, $1) }
            ),
            overallChecklistItems: syncedOverallChecklistItems,
            packingProgressEntries: trip.packingProgressEntries,
            expenses: trip.expenses
        )
    }

    private var expenseSyncedTrip: TripPlannerTrip {
        syncedTrip.normalizedForPersistence(currentUser: currentUserSnapshot)
    }

    private var effectivePlannerCurrencyCode: String {
        currencyPreferenceStore.reportingCurrency(for: trip.id, fallback: trip.effectivePlannerCurrencyCode)
    }

    private var limitedVisaNeeds: [TripPlannerTravelerVisaNeed] {
        Array(groupVisaNeeds.prefix(3))
    }

    @ViewBuilder
    private var checklistSection: some View {
        Button {
            openChecklistEditor()
        } label: {
            TripPlannerNavigationSectionCard(
                title: String(localized: "trip_planner.checklist.title"),
                subtitle: ""
            ) {
                TripPlannerChecklistPreviewSection(
                    trip: syncedTrip,
                    countries: displayedCountries,
                    groupVisaNeeds: groupVisaNeeds
                )
            }
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var tripDetailsSection: some View {
        TripPlannerEditableSectionCard(
            title: String(localized: "trip_planner.detail.trip_details"),
            subtitle: isDisplayedGroupTrip ? String(localized: "trip_planner.detail.group_trip") : String(localized: "trip_planner.detail.solo_trip")
        ) {
            NavigationLink {
                TripPlannerBasicsEditorView(trip: trip, onSave: saveTripChanges)
            } label: {
                Text("common.edit")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.black)
            }
            .buttonStyle(.plain)
        } content: {
            VStack(alignment: .leading, spacing: 12) {
                if let rangeText = TripPlannerDateFormatter.rangeText(start: trip.startDate, end: trip.endDate) {
                    Label(rangeText, systemImage: "calendar")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.black)
                }

                if !trip.notes.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("trip_planner.notes")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.black.opacity(0.75))

                        Text(trip.notes)
                            .font(.system(size: 16))
                            .foregroundStyle(.black)

                        TripPlannerDetectedLinkList(text: trip.notes)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var travelersSection: some View {
        TripPlannerEditableSectionCard(
            title: String(localized: "trip_planner.whos_going.title"),
            subtitle: displayedTravelers.isEmpty ? String(localized: "trip_planner.detail.just_you_for_now") : ""
        ) {
            NavigationLink {
                TripPlannerFriendsEditorView(trip: trip, onSave: saveTripChanges)
            } label: {
                Text("common.edit")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.black)
            }
            .buttonStyle(.plain)
        } content: {
            if displayedTravelers.isEmpty {
                TripPlannerInfoCard(
                    text: String(localized: "trip_planner.detail.no_friends_added"),
                    systemImage: "person"
                )
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    if isLoadingFriendProfiles && displayedFriends.isEmpty {
                        ProgressView("trip_planner.detail.loading_profiles")
                            .tint(.black)
                    }

                    ForEach(displayedTravelers) { friend in
                        Group {
                            if friend.id == sessionManager.userId {
                                TripPlannerSelectedFriendCard(friend: friend)
                            } else {
                                NavigationLink {
                                    TripPlannerProfileDestinationView(userId: friend.id)
                                } label: {
                                    TripPlannerSelectedFriendCard(friend: friend)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var countriesSection: some View {
        TripPlannerEditableSectionCard(
            title: String(localized: "trip_planner.countries.title"),
            subtitle: ""
        ) {
            NavigationLink {
                TripPlannerCountriesEditorView(trip: trip, onSave: saveTripChanges)
            } label: {
                Text("common.edit")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.black)
            }
            .buttonStyle(.plain)
        } content: {
            TripPlannerCountryNavigationGrid(
                countries: displayedCountries,
                onOpenCountry: { country in
                    selectedCountryForDetail = country
                }
            )
        }
    }

    @ViewBuilder
    private var expensesSectionLink: some View {
        let displayedTrip = expenseSyncedTrip

        VStack(spacing: 8) {
            TripPlannerReportingCurrencyControl(tripID: trip.id, fallback: trip.effectivePlannerCurrencyCode,
                suggestedCodes: TripPlannerCountryCurrencyContext.make(countryIds: trip.countryIds).localCurrencyCodes + displayedTrip.expenses.flatMap { [$0.entryCurrencyCode, $0.chargedCurrencyCode].compactMap { $0 } })
            NavigationLink {
            TripPlannerExpensesEditorView(
                trip: displayedTrip,
                participants: displayedTravelers,
                currencyCode: effectivePlannerCurrencyCode,
                onSave: saveTripChanges
            )
        } label: {
            TripPlannerNavigationSectionCard(
                title: String(localized: "trip_planner.expenses.title"),
                subtitle: ""
            ) {
                TripPlannerExpensesPreviewSection(
                    expenses: displayedTrip.expenses,
                    currencyCode: effectivePlannerCurrencyCode
                )
            }
        }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private var statsSectionLink: some View {
        NavigationLink {
            TripPlannerTripScoreBreakdownView(
                countries: displayedCountries,
                startDate: trip.startDate,
                endDate: trip.endDate,
                tripDayPlans: syncedTrip.dayPlans,
                weights: effectiveScoreWeights,
                preferredMonth: scoreWeightsStore.selectedMonth,
                isGroupTrip: isDisplayedGroupTrip,
                travelerCount: displayedTravelers.count,
                currencyCode: effectivePlannerCurrencyCode,
                passportLabel: tripPassportLabel,
                groupLanguageScoresByCountry: groupLanguageScoresByCountry,
                groupVisaNeeds: groupVisaNeeds
            )
        } label: {
            TripPlannerNavigationSectionCard(
                title: String(localized: "trip_planner.detail.trip_stats"),
                subtitle: ""
            ) {
                TripPlannerStatsPreviewSection(
                    countries: displayedCountries,
                    startDate: trip.startDate,
                    endDate: trip.endDate,
                    tripDayPlans: syncedTrip.dayPlans,
                    weights: effectiveScoreWeights,
                    preferredMonth: scoreWeightsStore.selectedMonth,
                    isGroupTrip: isDisplayedGroupTrip,
                    travelerCount: displayedTravelers.count,
                    currencyCode: effectivePlannerCurrencyCode,
                    groupVisaNeeds: limitedVisaNeeds
                )
            }
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var availabilitySectionLink: some View {
        TripPlannerSectionCard(
            title: String(localized: "trip_planner.availability.title"),
            subtitle: String(localized: "trip_planner.detail.availability_group_subtitle")
        ) {
            TripPlannerInlineAvailabilityEditor(
                trip: syncedTrip,
                onSave: saveTripChanges
            )
        }
    }

    var body: some View {
        ZStack {
            Theme.pageBackground("travel5")
                .ignoresSafeArea()

            VStack(spacing: 0) {
                Theme.titleBanner(trip.title)

                ScrollView {
                    VStack(spacing: 18) {
                        tripDetailsSection
                        travelersSection
                        countriesSection
                        checklistSection
                        expensesSectionLink
                        statsSectionLink
                        if isDisplayedGroupTrip {
                            availabilitySectionLink
                        }

                        TripPlannerSectionCard(
                            title: String(localized: "trip_planner.actions.title"),
                            subtitle: String(localized: "trip_planner.actions.subtitle")
                        ) {
                            VStack(spacing: 12) {
                                if trip.startDate != nil, trip.endDate != nil {
                                    Button {
                                        onAddToCalendar(trip)
                                    } label: {
                                        Label("trip_planner.actions.add_to_calendar", systemImage: "calendar.badge.plus")
                                            .font(.system(size: 15, weight: .bold))
                                            .foregroundStyle(.black)
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 12)
                                            .background(
                                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                                    .fill(Color.white.opacity(0.84))
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }

                                Button(role: .destructive) {
                                    showingDeleteOptions = true
                                } label: {
                                    Label("trip_planner.actions.delete_trip", systemImage: "trash")
                                        .font(.system(size: 15, weight: .bold))
                                        .foregroundStyle(.black)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 12)
                                        .background(
                                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                                .fill(Color.white.opacity(0.84))
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(.horizontal, Theme.pageHorizontalInset)
                    .padding(.top, 18)
                    .padding(.bottom, 32)
                }
                .scrollIndicators(.hidden)
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .tripPlannerNavigationChrome {
            EmptyView()
        }
        .confirmationDialog(String(localized: "trip_planner.delete.title"), isPresented: $showingDeleteOptions) {
            Button(String(localized: "trip_planner.delete.for_me"), role: .destructive) {
                pendingDeleteChoice = .justMe
            }

            Button(String(localized: "trip_planner.delete.for_everyone"), role: .destructive) {
                pendingDeleteChoice = .everyone
            }

            Button(String(localized: "common.cancel"), role: .cancel) {}
        } message: {
            Text("trip_planner.delete.options_message")
        }
        .alert(
            pendingDeleteChoice?.confirmationTitle ?? String(localized: "trip_planner.delete.title"),
            isPresented: Binding(
                get: { pendingDeleteChoice != nil },
                set: { newValue in
                    if !newValue {
                        pendingDeleteChoice = nil
                    }
                }
            ),
            presenting: pendingDeleteChoice
        ) { choice in
            Button(choice.title, role: .destructive) {
                onDelete(choice)
                pendingDeleteChoice = nil
            }

            Button(String(localized: "common.cancel"), role: .cancel) {
                pendingDeleteChoice = nil
            }
        } message: { choice in
            Text(choice.confirmationMessage)
        }
        .task(id: tripContentRefreshKey) {
            await loadTravelerProfiles()
            await loadCountryStats()
            await loadGroupLanguageScores()
            loadPassportPreferencesInBackground()
        }
        .navigationDestination(isPresented: $isShowingChecklistEditor) {
            if let presentation = checklistPresentation {
                TripPlannerChecklistEditorView(
                    trip: presentation.trip,
                    actorId: presentation.actorId,
                    actorName: presentation.actorName,
                    countries: presentation.countries,
                    groupVisaNeeds: presentation.groupVisaNeeds,
                    saveAction: presentation.saveAction
                )
            }
        }
        .navigationDestination(item: $selectedCountryForDetail) { country in
            CountryDetailView(country: country)
        }
    }

    private func openChecklistEditor() {
        checklistPresentation = TripPlannerChecklistPresentation(
            trip: syncedTrip,
            actorId: sessionManager.userId,
            actorName: checklistActorName,
            countries: displayedCountries,
            groupVisaNeeds: groupVisaNeeds,
            saveAction: TripPlannerTripSaveAction(handler: saveTripChanges)
        )
        isShowingChecklistEditor = true
    }

    @MainActor
    private func loadTravelerProfiles() async {
        let shouldShowBlockingLoader = displayedTravelers.isEmpty
        isLoadingFriendProfiles = shouldShowBlockingLoader
        defer { isLoadingFriendProfiles = false }

        if currentUserSnapshot == nil {
            currentUserSnapshot = Self.seededCurrentUserSnapshot(profileService: profileService)
        }

        var refreshed: [TripPlannerFriendSnapshot] = []
        var profilesByID: [UUID: Profile] = [:]
        var passportPreferencesByUserID: [UUID: PassportPreferences] = [:]

        if let currentUserId = sessionManager.userId {
            if let cached = profileService.memoryCachedProfile(userId: currentUserId) {
                profilesByID[currentUserId] = cached
                currentUserSnapshot = friendSnapshot(from: cached)
            } else {
                if let avatarSnapshot = profileService.cachedAvatarSnapshotIfAvailable(userId: currentUserId) {
                    currentUserSnapshot = friendSnapshot(from: avatarSnapshot)
                }
                refreshTravelerProfileInBackground(userId: currentUserId, role: .currentUser)
            }

            if let cachedPreferences = profileService.memoryCachedPassportPreferences(userId: currentUserId) {
                currentPassportPreferences = cachedPreferences
                passportPreferencesByUserID[currentUserId] = cachedPreferences
            } else if let cachedPreferences = profileService.cachedPassportPreferences(userId: currentUserId) {
                currentPassportPreferences = cachedPreferences
                passportPreferencesByUserID[currentUserId] = cachedPreferences
            } else if currentPassportPreferences != .empty {
                passportPreferencesByUserID[currentUserId] = currentPassportPreferences
            } else {
                TripPlannerDebugLog.message(
                    "Trip detail passport deferred user=\(TripPlannerDebugLog.userLabel(currentUserId)) role=currentUser"
                )
            }
        }

        if let ownerId = trip.ownerId, ownerId != sessionManager.userId {
            if let cachedOwner = profileService.memoryCachedProfile(userId: ownerId) {
                profilesByID[ownerId] = cachedOwner
                ownerSnapshot = friendSnapshot(from: cachedOwner)
            } else {
                if let avatarSnapshot = profileService.cachedAvatarSnapshotIfAvailable(userId: ownerId) {
                    ownerSnapshot = friendSnapshot(from: avatarSnapshot)
                }
                refreshTravelerProfileInBackground(userId: ownerId, role: .owner)
            }
        } else {
            ownerSnapshot = nil
        }

        for snapshot in trip.friends {
            if let cached = profileService.memoryCachedProfile(userId: snapshot.id) {
                profilesByID[snapshot.id] = cached
                refreshed.append(friendSnapshot(from: cached))
            } else {
                if let avatarSnapshot = profileService.cachedAvatarSnapshotIfAvailable(userId: snapshot.id) {
                    refreshed.append(friendSnapshot(from: avatarSnapshot))
                } else {
                    refreshed.append(snapshot)
                }
                refreshTravelerProfileInBackground(userId: snapshot.id, role: .friend)
            }

            if let cachedPreferences = profileService.memoryCachedPassportPreferences(userId: snapshot.id) {
                passportPreferencesByUserID[snapshot.id] = cachedPreferences
            } else if let cachedPreferences = profileService.cachedPassportPreferences(userId: snapshot.id) {
                passportPreferencesByUserID[snapshot.id] = cachedPreferences
            } else {
                TripPlannerDebugLog.message(
                    "Trip detail passport deferred user=\(TripPlannerDebugLog.userLabel(snapshot.id)) role=friend"
                )
            }
        }

        travelerProfiles = profilesByID
        travelerPassportPreferences = passportPreferencesByUserID

        if !refreshed.isEmpty {
            resolvedFriends = refreshed
        }

        if let ownerSnapshot, ownerSnapshot != trip.effectiveOwnerSnapshot {
            trip = trip.withOwnerSnapshot(ownerSnapshot)
        }
    }

    @MainActor
    private func loadPassportPreferencesInBackground() {
        let travelerIDs = displayedTravelers.map(\.id)
        let missingIDs = travelerIDs.filter { travelerId in
            if travelerId == sessionManager.userId, currentPassportPreferences != .empty {
                return false
            }

            return travelerPassportPreferences[travelerId] == nil
        }

        guard !missingIDs.isEmpty else { return }

        Task {
            let startedAt = Date().timeIntervalSinceReferenceDate
            TripPlannerDebugLog.message(
                "Trip detail passport background.start travelers=\(missingIDs.count)"
            )
            var fetchedPreferences: [UUID: PassportPreferences] = [:]

            await withTaskGroup(of: (UUID, PassportPreferences?).self) { group in
                for travelerId in missingIDs {
                    group.addTask {
                        let preferences = try? await profileService.fetchPassportPreferences(userId: travelerId)
                        return (travelerId, preferences)
                    }
                }

                for await (travelerId, preferences) in group {
                    if let preferences {
                        fetchedPreferences[travelerId] = preferences
                    }
                }
            }

            guard !fetchedPreferences.isEmpty else {
                TripPlannerDebugLog.message(
                    "Trip detail passport background.empty duration=\(TripPlannerDebugLog.durationText(since: startedAt))"
                )
                return
            }

            await MainActor.run {
                for (travelerId, preferences) in fetchedPreferences {
                    if travelerId == sessionManager.userId {
                        currentPassportPreferences = preferences
                    }
                    travelerPassportPreferences[travelerId] = preferences
                }
            }

            await loadCountryStats()
            TripPlannerDebugLog.message(
                "Trip detail passport background.success travelers=\(fetchedPreferences.count) duration=\(TripPlannerDebugLog.durationText(since: startedAt))"
            )
        }
    }

    private enum TravelerProfileRole {
        case currentUser
        case owner
        case friend
    }

    @MainActor
    private func refreshTravelerProfileInBackground(userId: UUID, role: TravelerProfileRole) {
        Task {
            let startedAt = Date().timeIntervalSinceReferenceDate
            TripPlannerDebugLog.message(
                "Trip detail traveler identity background.start user=\(TripPlannerDebugLog.userLabel(userId)) role=\(role)"
            )
            do {
                let snapshotRow = try await profileService.fetchAvatarSnapshot(userId: userId, useCache: true)
                await MainActor.run {
                    let snapshot = friendSnapshot(from: snapshotRow)

                    switch role {
                    case .currentUser:
                        currentUserSnapshot = snapshot
                    case .owner:
                        ownerSnapshot = snapshot
                        if ownerSnapshot != trip.effectiveOwnerSnapshot {
                            trip = trip.withOwnerSnapshot(snapshot)
                        }
                    case .friend:
                        if let index = resolvedFriends.firstIndex(where: { $0.id == userId }) {
                            resolvedFriends[index] = snapshot
                        } else if trip.friends.contains(where: { $0.id == userId }) {
                            resolvedFriends.append(snapshot)
                        }
                    }

                    TripPlannerDebugLog.message(
                        "Trip detail traveler identity background.success user=\(TripPlannerDebugLog.userLabel(userId)) role=\(role) duration=\(TripPlannerDebugLog.durationText(since: startedAt)) avatar=\(snapshot.avatarURL == nil ? "nil" : "app")"
                    )
                }
            } catch {
                TripPlannerDebugLog.message(
                    "Trip detail traveler identity background.failed user=\(TripPlannerDebugLog.userLabel(userId)) role=\(role) duration=\(TripPlannerDebugLog.durationText(since: startedAt)) error=\(SocialFeedDebug.describe(error))"
                )
            }
        }
    }

    private func friendSnapshot(from snapshot: ProfileAvatarSnapshot) -> TripPlannerFriendSnapshot {
        return TripPlannerFriendSnapshot(
            id: snapshot.id,
            displayName: snapshot.displayName,
            username: snapshot.username,
            avatarURL: snapshot.avatarUrl
        )
    }

    private func friendSnapshot(from profile: Profile) -> TripPlannerFriendSnapshot {
        return TripPlannerFriendSnapshot(
            id: profile.id,
            displayName: profile.tripDisplayName,
            username: profile.username,
            avatarURL: profile.avatarUrl
        )
    }

    private var tripPassportLabel: String {
        if currentPassportPreferences.nationalityCountryCodes.count > 1 {
            return String(localized: "trip_planner.visa.best_saved_passport")
        }

        if let code = currentPassportPreferences.effectivePassportCountryCode {
            return CountrySelectionFormatter.localizedName(for: code)
        }

        return visaStore.activePassportLabel ?? String(localized: "trip_planner.visa.default_passport_label")
    }

    @MainActor
    private func loadCountryStats() async {
        var countries = CountryAPI.loadCachedCountries() ?? []

        if let fresh = await CountryAPI.refreshCountriesIfNeeded(minInterval: 60), !fresh.isEmpty {
            countries = fresh
        }

        let selected = countries
            .filter { trip.countryIds.contains($0.id) }
            .sorted { lhs, rhs in
                let lhsIndex = trip.countryIds.firstIndex(of: lhs.id) ?? 0
                let rhsIndex = trip.countryIds.firstIndex(of: rhs.id) ?? 0
                return lhsIndex < rhsIndex
            }

        guard !selected.isEmpty else {
            resolvedCountries = []
            groupVisaNeeds = []
            return
        }

        let hydratedCountries = await visaStore.hydrate(
            countries: selected,
            passportCountryCodes: currentPassportPreferences.nationalityCountryCodes,
            fallbackPassportCountryCode: currentPassportPreferences.effectivePassportCountryCode
        )
        resolvedCountries = hydratedCountries

        let travelers = displayedTravelers
        var needs: [TripPlannerTravelerVisaNeed] = []

        for traveler in travelers {
            let preferences = travelerPassportPreferences[traveler.id] ?? .empty
            let travelerCountries = await visaStore.hydrate(
                countries: selected,
                passportCountryCodes: preferences.nationalityCountryCodes,
                fallbackPassportCountryCode: preferences.effectivePassportCountryCode
            )

            for country in travelerCountries {
                guard let visaType = country.visaType else { continue }

                let needsAdvanceVisa = ["evisa", "visa_required", "entry_permit", "ban"].contains(visaType)
                let exceedsAllowedStay = {
                    guard
                        let tripLengthDays = tripLengthDays,
                        let allowedDays = country.visaAllowedDays
                    else {
                        return false
                    }

                    return tripLengthDays > allowedDays
                }()

                guard needsAdvanceVisa || exceedsAllowedStay else { continue }

                needs.append(
                    TripPlannerTravelerVisaNeed(
                        travelerId: traveler.id,
                        travelerName: traveler.displayName,
                        countryID: country.id,
                        countryName: country.localizedDisplayName,
                        countryFlag: country.flagEmoji,
                        passportLabel: country.visaRecommendedPassportLabel ?? country.visaPassportLabel ?? resolvedPassportLabel(for: preferences),
                        visaType: visaType,
                        allowedDays: country.visaAllowedDays,
                        exceedsAllowedStay: exceedsAllowedStay
                    )
                )
            }
        }

        groupVisaNeeds = needs.sorted { lhs, rhs in
            if lhs.travelerName != rhs.travelerName {
                return lhs.travelerName.localizedCaseInsensitiveCompare(rhs.travelerName) == .orderedAscending
            }

            return lhs.countryName.localizedCaseInsensitiveCompare(rhs.countryName) == .orderedAscending
        }
    }

    private var tripLengthDays: Int? {
        guard let startDate = trip.startDate, let endDate = trip.endDate else { return nil }
        let calendar = Calendar.current
        let days = calendar.dateComponents(
            [.day],
            from: calendar.startOfDay(for: startDate),
            to: calendar.startOfDay(for: endDate)
        ).day ?? 0
        return max(days + 1, 1)
    }

    private func resolvedPassportLabel(for preferences: PassportPreferences) -> String {
        if let code = preferences.effectivePassportCountryCode {
            return CountrySelectionFormatter.localizedName(for: code)
        }

        return String(localized: "trip_planner.visa.saved_passport")
    }

    @MainActor
    private func loadGroupLanguageScores() async {
        let countries = displayedCountries
        guard !countries.isEmpty else {
            groupLanguageScoresByCountry = [:]
            return
        }

        let allTravelerLanguages = travelerProfiles.values.flatMap(\.languages)
        guard !allTravelerLanguages.isEmpty else {
            groupLanguageScoresByCountry = [:]
            return
        }

        var scores: [String: Int] = [:]

        for country in countries {
            do {
                guard let languageProfile = try await TripPlannerCountryLanguageProfileStore.shared.profile(for: country.iso2) else {
                    continue
                }

                if let score = TripPlannerGroupLanguageCompatibilityScorer.score(
                    travelerLanguages: allTravelerLanguages,
                    countryProfile: languageProfile
                ) {
                    scores[country.id] = score
                }
            } catch {
                continue
            }
        }

        groupLanguageScoresByCountry = scores
    }
}

private struct TripPlannerBasicsEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var sessionManager: SessionManager

    let trip: TripPlannerTrip
    let onSave: (TripPlannerTrip) -> Void

    @State private var title: String
    @State private var notes: String
    @State private var includeDates: Bool
    @State private var startDate: Date
    @State private var endDate: Date

    private let profileService = ProfileService(supabase: SupabaseManager.shared)

    init(trip: TripPlannerTrip, onSave: @escaping (TripPlannerTrip) -> Void) {
        self.trip = trip
        self.onSave = onSave
        _title = State(initialValue: trip.title)
        _notes = State(initialValue: trip.notes)
        _includeDates = State(initialValue: trip.startDate != nil || trip.endDate != nil)
        _startDate = State(initialValue: trip.startDate ?? Date())
        _endDate = State(initialValue: trip.endDate ?? Calendar.current.date(byAdding: .day, value: 7, to: trip.startDate ?? Date()) ?? Date())
    }

    var body: some View {
        ZStack {
            Theme.pageBackground("travel2")
                .ignoresSafeArea()

            VStack(spacing: 0) {
                Theme.titleBanner(String(localized: "trip_planner.detail.trip_details"))

                ScrollView {
                    TripPlannerSectionCard(
                        title: String(localized: "trip_planner.detail.basics"),
                        subtitle: String(localized: "trip_planner.detail.basics_subtitle")
                    ) {
                        VStack(alignment: .leading, spacing: 14) {
                            TripPlannerTextInput(
                                title: String(localized: "trip_planner.trip_name"),
                                text: $title,
                                placeholder: String(localized: "trip_planner.trip_name_placeholder")
                            )

                            TripPlannerTextInput(
                                title: String(localized: "trip_planner.notes"),
                                text: $notes,
                                placeholder: String(localized: "trip_planner.notes_placeholder"),
                                axis: .vertical
                            )

                            Toggle("trip_planner.add_tentative_dates", isOn: $includeDates)
                                .tint(.black)

                            if includeDates {
                                DatePicker("trip_planner.start", selection: $startDate, displayedComponents: .date)
                                    .tint(.black)

                                DatePicker("trip_planner.end", selection: $endDate, in: startDate..., displayedComponents: .date)
                                    .tint(.black)
                            }
                        }
                    }
                    .padding(.horizontal, Theme.pageHorizontalInset)
                    .padding(.top, 18)
                    .padding(.bottom, 32)
                }
                .scrollIndicators(.hidden)
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .tripPlannerNavigationChrome {
            Button(String(localized: "common.save")) {
                onSave(
                    TripPlannerTrip(
                        id: trip.id,
                        createdAt: trip.createdAt,
                        title: title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? trip.title : title.trimmingCharacters(in: .whitespacesAndNewlines),
                        notes: notes.trimmingCharacters(in: .whitespacesAndNewlines),
                        startDate: includeDates ? startDate : nil,
                        endDate: includeDates ? endDate : nil,
                        countryIds: trip.countryIds,
                        countryNames: trip.countryNames,
                        friendIds: trip.friendIds,
                        friendNames: trip.friendNames,
                        friends: trip.friends,
                        ownerId: trip.ownerId,
                        ownerSnapshot: trip.effectiveOwnerSnapshot,
                        plannerCurrencyCode: trip.plannerCurrencyCode,
                        availability: updatedAvailability(),
                        dayPlans: TripPlannerDayPlanBuilder.syncedDayPlans(
                            existingPlans: trip.dayPlans,
                            startDate: includeDates ? startDate : nil,
                            endDate: includeDates ? endDate : nil,
                            countries: zip(trip.countryIds, trip.countryNames).map { ($0, $1) }
                        ),
                        overallChecklistItems: trip.overallChecklistItems,
                        packingProgressEntries: trip.packingProgressEntries,
                        expenses: trip.expenses
                    )
                )
                dismiss()
            }
            .foregroundStyle(.black)
            .font(.system(size: 17, weight: .semibold))
        }
        .onChange(of: startDate) { _, newValue in
            if endDate < newValue {
                endDate = newValue
            }
        }
    }

    private func updatedAvailability() -> [TripPlannerAvailabilityProposal] {
        let currentUserId = sessionManager.userId ?? SupabaseManager.shared.currentUserId
        let currentParticipantId = currentUserId?.uuidString ?? "self"
        let currentProfile = currentUserId.flatMap { profileService.memoryCachedProfile(userId: $0) }
        let nonSelf = trip.normalizedAvailabilityProposals(currentUserId: currentUserId)
            .filter { $0.participantId != currentParticipantId }
        guard includeDates else { return nonSelf }

        return nonSelf + [
            TripPlannerAvailabilityProposal(
                id: UUID(),
                participantId: currentParticipantId,
                participantName: currentProfile?.tripDisplayName ?? String(localized: "trip_planner.you"),
                participantUsername: currentProfile?.username,
                participantAvatarURL: currentProfile?.avatarUrl,
                kind: .exactDates,
                startDate: startDate,
                endDate: endDate
            )
        ]
    }
}

private struct TripPlannerFriendsEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var sessionManager: SessionManager

    let trip: TripPlannerTrip
    let onSave: (TripPlannerTrip) -> Void

    @State private var friends: [Profile] = []
    @State private var selectedFriendIds: Set<UUID>
    @State private var isLoading = true
    @State private var errorMessage: String?
    @StateObject private var usernameSearch = TripPlannerUsernameSearchController()

    private let friendService = FriendService()
    private let supabase = SupabaseManager.shared

    init(trip: TripPlannerTrip, onSave: @escaping (TripPlannerTrip) -> Void) {
        self.trip = trip
        self.onSave = onSave
        _selectedFriendIds = State(initialValue: Set(trip.friendIds))
    }

    var body: some View {
        ZStack {
            Theme.pageBackground("travel2")
                .ignoresSafeArea()

            VStack(spacing: 0) {
                Theme.titleBanner(String(localized: "trip_planner.whos_going.title"))

                if isLoading {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("trip_planner.friends.loading")
                            .foregroundStyle(.black)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        VStack(spacing: 18) {
                            TripPlannerSectionCard(
                                title: String(localized: "trip_planner.travel_friends"),
                                subtitle: String(localized: "trip_planner.friends.subtitle")
                            ) {
                                if let errorMessage {
                                    TripPlannerInfoCard(
                                        text: errorMessage,
                                        systemImage: "exclamationmark.triangle.fill"
                                    )
                                } else if friends.isEmpty {
                                    TripPlannerInfoCard(
                                        text: String(localized: "trip_planner.friends.none_added_yet"),
                                        systemImage: "person.2.slash"
                                    )
                                } else {
                                    LazyVStack(spacing: 10) {
                                        ForEach(friends.sorted(by: { displayName(for: $0) < displayName(for: $1) })) { friend in
                                            Button {
                                                toggle(friend.id)
                                            } label: {
                                                TripPlannerFriendRow(
                                                    profile: friend,
                                                    isSelected: selectedFriendIds.contains(friend.id),
                                                    displayName: displayName(for: friend)
                                                )
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }

                                TripPlannerTextInput(
                                    title: String(localized: "trip_planner.add_by_username"),
                                    text: $usernameSearch.query,
                                    placeholder: "@username"
                                )

                                if usernameSearch.isSearching {
                                    ProgressView()
                                        .tint(.black)
                                } else if !usernameSearch.results.isEmpty {
                                    LazyVStack(spacing: 10) {
                                        ForEach(usernameSearch.results) { profile in
                                            Button {
                                                addSearchedUser(profile)
                                            } label: {
                                                TripPlannerFriendRow(
                                                    profile: profile,
                                                    isSelected: selectedFriendIds.contains(profile.id),
                                                    displayName: displayName(for: profile)
                                                )
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, Theme.pageHorizontalInset)
                            .padding(.top, 18)
                            .padding(.bottom, 32)
                        }
                    }
                    .scrollIndicators(.hidden)
                }
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .tripPlannerNavigationChrome {
            Button(String(localized: "common.save")) {
                let selectedFriends = friends
                    .filter { selectedFriendIds.contains($0.id) }
                    .sorted { displayName(for: $0) < displayName(for: $1) }

                onSave(
                    TripPlannerTrip(
                        id: trip.id,
                        createdAt: trip.createdAt,
                        title: trip.title,
                        notes: trip.notes,
                        startDate: trip.startDate,
                        endDate: trip.endDate,
                        countryIds: trip.countryIds,
                        countryNames: trip.countryNames,
                        friendIds: selectedFriends.map(\.id),
                        friendNames: selectedFriends.map(displayName),
                        friends: selectedFriends.map(friendSnapshot),
                        ownerId: trip.ownerId,
                        ownerSnapshot: trip.effectiveOwnerSnapshot,
                        plannerCurrencyCode: trip.plannerCurrencyCode,
                        availability: preservedAvailability(with: selectedFriends.map(friendSnapshot)),
                        dayPlans: trip.dayPlans,
                        overallChecklistItems: trip.overallChecklistItems,
                        packingProgressEntries: trip.packingProgressEntries,
                        expenses: trip.expenses
                    )
                )
                dismiss()
            }
            .foregroundStyle(.black)
            .font(.system(size: 17, weight: .semibold))
        }
        .task {
            await loadFriends()
        }
        .onChange(of: usernameSearch.query) { _, _ in
            usernameSearch.scheduleSearch(excluding: sessionManager.userId)
        }
        .onDisappear {
            usernameSearch.cancel()
        }
    }

    @MainActor
    private func loadFriends() async {
        defer { isLoading = false }

        guard let userId = sessionManager.userId else {
            errorMessage = String(localized: "trip_planner.friends.sign_in_required")
            return
        }

        do {
            async let fetchedFriendsTask = friendService.fetchFriends(for: userId)
            async let existingParticipantsTask = fetchProfiles(for: trip.friendIds)
            let fetchedFriends = try await fetchedFriendsTask
            let existingParticipants = try await existingParticipantsTask
            friends = mergedProfiles(fetchedFriends + existingParticipants)
        } catch {
            errorMessage = String(localized: "trip_planner.friends.load_error")
        }
    }

    private func toggle(_ id: UUID) {
        if selectedFriendIds.contains(id) {
            selectedFriendIds.remove(id)
        } else {
            selectedFriendIds.insert(id)
        }
    }

    private func addSearchedUser(_ profile: Profile) {
        friends = mergedProfiles(friends + [profile])
        selectedFriendIds.insert(profile.id)
        usernameSearch.reset()
    }

    private func fetchProfiles(for ids: [UUID]) async throws -> [Profile] {
        guard !ids.isEmpty else { return [] }

        let response: PostgrestResponse<[Profile]> = try await supabase.client
            .from("profiles")
            .select("*")
            .in("id", values: ids.map(\.uuidString))
            .execute()

        return response.value
    }

    private func mergedProfiles(_ profiles: [Profile]) -> [Profile] {
        var seen = Set<UUID>()
        return profiles.filter { profile in
            seen.insert(profile.id).inserted
        }
    }

    private func displayName(for profile: Profile) -> String {
        profile.tripDisplayName
    }

    private func friendSnapshot(for profile: Profile) -> TripPlannerFriendSnapshot {
        TripPlannerFriendSnapshot(
            id: profile.id,
            displayName: displayName(for: profile),
            username: profile.username,
            avatarURL: profile.avatarUrl
        )
    }

    private func preservedAvailability(with selectedFriends: [TripPlannerFriendSnapshot]) -> [TripPlannerAvailabilityProposal] {
        guard !selectedFriends.isEmpty else { return [] }
        let currentUserId = sessionManager.userId ?? supabase.currentUserId
        let validIds = Set(selectedFriends.map { $0.id.uuidString })
            .union([trip.ownerId?.uuidString, currentUserId?.uuidString].compactMap { $0 })
        let normalizedProposals = trip.normalizedAvailabilityProposals(currentUserId: currentUserId)
        TripPlannerDebugLog.probe(
            "TripPlannerFriendsEditor.preserved_availability",
            "trip=\(TripPlannerDebugLog.tripLabel(trip)) current=\(TripPlannerDebugLog.userLabel(currentUserId)) owner=\(TripPlannerDebugLog.userLabel(trip.ownerId)) selected=\(selectedFriends.map { "\($0.id.uuidString)=\($0.displayName)" }.joined(separator: ",")) kept=\(normalizedProposals.filter { validIds.contains($0.participantId) }.map { "\($0.participantId)=\($0.participantName):\($0.kind.rawValue)" }.joined(separator: ","))"
        )
        return normalizedProposals.filter { validIds.contains($0.participantId) }
    }
}

private struct TripPlannerInlineAvailabilityEditor: View {
    @EnvironmentObject private var sessionManager: SessionManager

    let trip: TripPlannerTrip
    let onSave: (TripPlannerTrip) -> Void

    @State private var proposals: [TripPlannerAvailabilityProposal]
    @State private var selectedMonth: Date
    @State private var selectedDates: Set<Date>
    @State private var expandedTravelerIds: Set<String> = []

    init(trip: TripPlannerTrip, onSave: @escaping (TripPlannerTrip) -> Void) {
        self.trip = trip
        self.onSave = onSave
        let currentUserId = SupabaseManager.shared.currentUserId
        let currentParticipantId = Self.currentParticipantID(for: trip, currentUserId: currentUserId)
        let normalizedProposals = Self.editableProposals(
            from: trip.normalizedAvailabilityProposals(currentUserId: currentUserId),
            currentParticipantId: currentParticipantId
        )
        let initialMonth = TripPlannerAvailabilityCalculator.primaryDisplayMonth(for: trip)
            ?? TripPlannerAvailabilityCalculator.startOfMonth(for: Date())
        _proposals = State(initialValue: normalizedProposals)
        _selectedMonth = State(initialValue: initialMonth)
        _selectedDates = State(initialValue: Self.selectedDates(
            from: normalizedProposals,
            currentParticipantId: currentParticipantId
        ))
    }

    private var participants: [TripPlannerAvailabilityParticipant] {
        trip.availabilityParticipants(currentUserId: sessionManager.userId)
    }

    private var currentParticipant: TripPlannerAvailabilityParticipant {
        participants.first(where: { $0.id == currentParticipantId }) ?? .you
    }

    private var currentParticipantId: String {
        Self.currentParticipantID(for: trip, currentUserId: sessionManager.userId)
    }

    private var overlapMatches: [TripPlannerAvailabilityOverlap] {
        TripPlannerAvailabilityCalculator.overlaps(for: trip, proposals: proposals)
    }

    private var everyoneHasAvailability: Bool {
        !participants.isEmpty && participants.allSatisfy { participant in
            hasAvailability(for: participant.id)
        }
    }

    private var currentParticipantColor: Color {
        participantColors[currentParticipantId] ?? TripPlannerAvailabilityTheme.color(at: 0)
    }

    private var participantColors: [String: Color] {
        TripPlannerAvailabilityTheme.colors(for: participants)
    }

    private var selectedDateRangeText: String {
        let sorted = selectedDates.sorted()
        guard let first = sorted.first else { return String(localized: "trip_planner.availability.tap_dates") }
        guard sorted.count > 1 else {
            return AppDateFormatting.dateString(from: first, dateStyle: .medium)
        }
        return AppNumberFormatting.localizedDigits(
            in: String(
                format: String(localized: "trip_planner.availability.dates_selected_format"),
                locale: AppDisplayLocale.current,
                sorted.count
            )
        )
    }

    private var availabilitySignature: String {
        trip.availability
            .sorted { $0.id.uuidString < $1.id.uuidString }
            .map { "\($0.id.uuidString):\($0.participantId):\($0.kind.rawValue):\($0.startDate.timeIntervalSince1970):\($0.endDate.timeIntervalSince1970)" }
            .joined(separator: "|")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            monthPicker
            availabilityLegend

            TripPlannerAvailabilitySelectionMonth(
                month: selectedMonth,
                proposals: proposals,
                participants: participants,
                selectedDates: selectedDates,
                participantColors: participantColors,
                selectedColor: currentParticipantColor,
                onToggleDate: toggleSelectedDate
            )

            suggestedWindowsSection

            travelerAvailabilityList
        }
        .onAppear {
            logParticipantResolution("appear")
        }
        .onChange(of: availabilitySignature) { _, _ in
            resetFromTrip()
        }
    }

    private var availabilityLegend: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(participants.enumerated()), id: \.1.id) { index, participant in
                    TripPlannerAvailabilityParticipantBubble(
                        participant: participant,
                        color: participantColors[participant.id] ?? TripPlannerAvailabilityTheme.color(at: index),
                        isComplete: hasAvailability(for: participant.id)
                    )
                }

                TripPlannerAvailabilityEveryoneBubble(isComplete: everyoneHasAvailability)
            }
        }
    }

    private var monthPicker: some View {
        HStack(spacing: 10) {
            Button {
                moveSelectedMonth(by: -1)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(TripPlannerAvailabilityTheme.ink)
                    .frame(width: 38, height: 38)
                    .background(Circle().fill(Color.white.opacity(0.84)))
            }
            .buttonStyle(.plain)

            Spacer()

            Text(TripPlannerAvailabilityCalculator.monthTitle(for: selectedMonth))
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(TripPlannerAvailabilityTheme.ink)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Capsule().fill(Color.white.opacity(0.86)))

            Spacer()

            Button {
                moveSelectedMonth(by: 1)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(TripPlannerAvailabilityTheme.ink)
                    .frame(width: 38, height: 38)
                    .background(Circle().fill(Color.white.opacity(0.84)))
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private var suggestedWindowsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("trip_planner.availability.suggested_windows")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(.black)

            if overlapMatches.isEmpty {
                TripPlannerInfoCard(
                    text: String(localized: "trip_planner.availability.shared_dates_hint"),
                    systemImage: "sparkles"
                )
            } else {
                TripPlannerBestMatchHero(overlap: overlapMatches[0])

                ForEach(Array(overlapMatches.dropFirst().prefix(4).enumerated()), id: \.element.id) { index, overlap in
                    TripPlannerAvailabilityMatchCard(
                        rank: index + 2,
                        overlap: overlap
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var travelerAvailabilityList: some View {
        let groups = groupedProposals()
        if groups.isEmpty {
            EmptyView()
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Text("trip_planner.availability.by_traveler")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.black)

                ForEach(Array(groups.enumerated()), id: \.1.participant.id) { index, group in
                    TripPlannerTravelerAvailabilityRow(
                        participant: group.participant,
                        proposals: group.proposals,
                        color: participantColors[group.participant.id] ?? TripPlannerAvailabilityTheme.color(at: index),
                        isExpanded: expandedTravelerIds.contains(group.participant.id),
                        onToggle: {
                            if expandedTravelerIds.contains(group.participant.id) {
                                expandedTravelerIds.remove(group.participant.id)
                            } else {
                                expandedTravelerIds.insert(group.participant.id)
                            }
                        }
                    )
                }
            }
        }
    }

    private func groupedProposals() -> [(participant: TripPlannerAvailabilityParticipant, proposals: [TripPlannerAvailabilityProposal])] {
        participants.compactMap { participant in
            let matches = proposals.filter { $0.participantId == participant.id }.sorted { $0.startDate < $1.startDate }
            guard !matches.isEmpty else { return nil }
            return (participant, matches)
        }
    }

    private func hasAvailability(for participantId: String) -> Bool {
        proposals.contains { $0.participantId == participantId }
    }

    private func toggleSelectedDate(_ date: Date) {
        let normalized = Calendar.current.startOfDay(for: date)
        if selectedDates.contains(normalized) {
            selectedDates.remove(normalized)
        } else {
            selectedDates.insert(normalized)
        }
        syncSelectedDatesToProposals()
    }

    private func syncSelectedDatesToProposals() {
        proposals.removeAll {
            $0.participantId == currentParticipantId
                && ($0.kind == .exactDates || $0.kind == .flexibleMonth)
        }
        proposals.append(contentsOf: Self.exactDateProposals(
            from: selectedDates,
            participant: currentParticipant
        ))
        proposals.sort { $0.startDate < $1.startDate }
        persist()
    }

    private func moveSelectedMonth(by value: Int) {
        if let next = Calendar.current.date(byAdding: .month, value: value, to: selectedMonth) {
            selectedMonth = TripPlannerAvailabilityCalculator.startOfMonth(for: next)
        }
    }

    private func persist() {
        onSave(savedTrip(with: proposals))
    }

    private func savedTrip(with proposals: [TripPlannerAvailabilityProposal]) -> TripPlannerTrip {
        TripPlannerTrip(
            id: trip.id,
            createdAt: trip.createdAt,
            title: trip.title,
            notes: trip.notes,
            startDate: trip.startDate,
            endDate: trip.endDate,
            countryIds: trip.countryIds,
            countryNames: trip.countryNames,
            friendIds: trip.friendIds,
            friendNames: trip.friendNames,
            friends: trip.friends,
            ownerId: trip.ownerId,
            ownerSnapshot: trip.effectiveOwnerSnapshot,
            plannerCurrencyCode: trip.plannerCurrencyCode,
            availability: proposals.sorted { $0.startDate < $1.startDate },
            dayPlans: trip.dayPlans,
            overallChecklistItems: trip.overallChecklistItems,
            packingProgressEntries: trip.packingProgressEntries,
            expenses: trip.expenses
        )
    }

    private func resetFromTrip() {
        let normalizedProposals = Self.editableProposals(
            from: trip.normalizedAvailabilityProposals(currentUserId: sessionManager.userId),
            currentParticipantId: currentParticipantId
        )
        proposals = normalizedProposals
        selectedDates = Self.selectedDates(from: normalizedProposals, currentParticipantId: currentParticipantId)
    }

    private static func editableProposals(
        from proposals: [TripPlannerAvailabilityProposal],
        currentParticipantId: String
    ) -> [TripPlannerAvailabilityProposal] {
        proposals
            .filter { !($0.participantId == currentParticipantId && $0.kind == .flexibleMonth) }
            .sorted { $0.startDate < $1.startDate }
    }

    private static func selectedDates(
        from proposals: [TripPlannerAvailabilityProposal],
        currentParticipantId: String
    ) -> Set<Date> {
        Set(proposals
            .filter { $0.participantId == currentParticipantId && $0.kind == .exactDates }
            .flatMap { dates(from: $0.startDate, through: $0.endDate) })
    }

    private static func exactDateProposals(
        from dates: Set<Date>,
        participant: TripPlannerAvailabilityParticipant
    ) -> [TripPlannerAvailabilityProposal] {
        contiguousRanges(from: dates).map { range in
            TripPlannerAvailabilityProposal(
                participantId: participant.id,
                participantName: participant.name,
                participantUsername: participant.username,
                participantAvatarURL: participant.avatarURL,
                kind: .exactDates,
                startDate: range.start,
                endDate: range.end
            )
        }
    }

    private static func contiguousRanges(from dates: Set<Date>) -> [(start: Date, end: Date)] {
        let calendar = Calendar.current
        let sorted = dates.map { calendar.startOfDay(for: $0) }.sorted()
        guard let first = sorted.first else { return [] }

        var ranges: [(start: Date, end: Date)] = []
        var currentStart = first
        var currentEnd = first

        for date in sorted.dropFirst() {
            let nextDay = calendar.date(byAdding: .day, value: 1, to: currentEnd) ?? currentEnd
            if calendar.isDate(date, inSameDayAs: nextDay) {
                currentEnd = date
            } else {
                ranges.append((currentStart, currentEnd))
                currentStart = date
                currentEnd = date
            }
        }

        ranges.append((currentStart, currentEnd))
        return ranges
    }

    private static func dates(from startDate: Date, through endDate: Date) -> [Date] {
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: startDate)
        let end = calendar.startOfDay(for: endDate)
        guard start <= end else { return [] }

        var dates: [Date] = []
        var current = start
        while current <= end {
            dates.append(current)
            guard let next = calendar.date(byAdding: .day, value: 1, to: current) else { break }
            current = next
        }
        return dates
    }

    private static func currentParticipantID(for trip: TripPlannerTrip, currentUserId: UUID?) -> String {
        if let currentUserId {
            return currentUserId.uuidString
        }
        return trip.ownerId?.uuidString ?? "self"
    }

    private func logParticipantResolution(_ context: String) {
        let participantSummary = participants.map {
            "\($0.id)=\($0.name)"
        }.joined(separator: ",")
        let proposalSummary = proposals.map {
            "\($0.participantId)=\($0.participantName):\($0.kind.rawValue)"
        }.joined(separator: ",")
        TripPlannerDebugLog.probe(
            "TripPlannerInlineAvailabilityEditor.participants",
            "context=\(context) trip=\(TripPlannerDebugLog.tripLabel(trip)) current=\(TripPlannerDebugLog.userLabel(sessionManager.userId)) owner=\(TripPlannerDebugLog.userLabel(trip.ownerId)) ownerSnapshot=\(trip.effectiveOwnerSnapshot?.displayName ?? "nil") participants=\(participantSummary) proposals=\(proposalSummary)"
        )
    }
}

private struct TripPlannerAvailabilityEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var sessionManager: SessionManager

    let trip: TripPlannerTrip
    let onSave: (TripPlannerTrip) -> Void

    @State private var proposals: [TripPlannerAvailabilityProposal]
    @State private var selectedMonth = TripPlannerAvailabilityCalculator.startOfMonth(for: Date())
    @State private var selectedDates: Set<Date>
    @State private var expandedTravelerIds: Set<String> = []

    init(trip: TripPlannerTrip, onSave: @escaping (TripPlannerTrip) -> Void) {
        self.trip = trip
        self.onSave = onSave
        let currentUserId = SupabaseManager.shared.currentUserId
        let currentParticipantId = Self.currentParticipantID(for: trip, currentUserId: currentUserId)
        let normalizedProposals = Self.editableProposals(
            from: trip.normalizedAvailabilityProposals(currentUserId: currentUserId),
            currentParticipantId: currentParticipantId
        )
        _proposals = State(initialValue: normalizedProposals)
        _selectedDates = State(initialValue: Self.initialSelectedDates(
            from: normalizedProposals,
            currentParticipantId: currentParticipantId
        ))
    }

    private var participants: [TripPlannerAvailabilityParticipant] {
        trip.availabilityParticipants(currentUserId: sessionManager.userId)
    }

    private var currentParticipant: TripPlannerAvailabilityParticipant {
        participants.first(where: { $0.id == currentParticipantId }) ?? .you
    }

    private var currentParticipantId: String {
        Self.currentParticipantID(for: trip, currentUserId: sessionManager.userId)
    }

    private var overlapMatches: [TripPlannerAvailabilityOverlap] {
        TripPlannerAvailabilityCalculator.overlaps(for: trip, proposals: proposals)
    }

    private var monthOptions: [Date] {
        let calendar = Calendar.current
        let allDates = proposals.flatMap { [$0.startDate, $0.endDate] }
        let start = TripPlannerAvailabilityCalculator.startOfMonth(for: allDates.min() ?? Date())
        return (0..<12).compactMap { calendar.date(byAdding: .month, value: $0, to: start) }
    }

    private var currentParticipantColor: Color {
        participantColors[currentParticipantId] ?? TripPlannerAvailabilityTheme.color(at: 0)
    }

    private var participantColors: [String: Color] {
        TripPlannerAvailabilityTheme.colors(for: participants)
    }

    private var selectedDateRangeText: String {
        let sorted = selectedDates.sorted()
        guard let first = sorted.first else { return String(localized: "trip_planner.availability.no_exact_days") }

        if sorted.count == 1 {
            return AppDateFormatting.dateString(from: first, dateStyle: .medium)
        }

        return AppNumberFormatting.localizedDigits(
            in: String(
                format: String(localized: "trip_planner.availability.dates_selected_format"),
                locale: AppDisplayLocale.current,
                sorted.count
            )
        )
    }

    var body: some View {
        ZStack {
            Theme.pageBackground("travel2")
                .ignoresSafeArea()

            VStack(spacing: 0) {
                Theme.titleBanner(String(localized: "trip_planner.availability.title"))

                ScrollView {
                    VStack(spacing: 18) {
                        TripPlannerSectionCard(
                            title: String(localized: "trip_planner.availability.suggested_dates_title"),
                            subtitle: overlapMatches.isEmpty ? String(localized: "trip_planner.availability.add_to_generate") : String(localized: "trip_planner.availability.ranked_by_shared")
                        ) {
                            VStack(alignment: .leading, spacing: 10) {
                                if overlapMatches.isEmpty {
                                    TripPlannerInfoCard(
                                        text: String(localized: "trip_planner.availability.no_shared_window"),
                                        systemImage: "sparkles"
                                    )
                                } else {
                                    TripPlannerBestMatchHero(
                                        overlap: overlapMatches[0]
                                    )

                                    ForEach(Array(overlapMatches.dropFirst().prefix(2).enumerated()), id: \.element.id) { index, overlap in
                                        TripPlannerAvailabilityMatchCard(
                                            rank: index + 2,
                                            overlap: overlap
                                        )
                                    }
                                }
                            }
                        }

                        TripPlannerSectionCard(
                            title: String(localized: "trip_planner.availability.your_availability"),
                            subtitle: selectedDateRangeText
                        ) {
                            VStack(alignment: .leading, spacing: 14) {
                                HStack(spacing: 12) {
                                    TripPlannerAvatarView(
                                        name: currentParticipant.name,
                                        username: currentParticipant.username ?? currentParticipant.name,
                                        avatarURL: currentParticipant.avatarURL,
                                        size: 42
                                    )

                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(currentParticipant.name)
                                            .font(.system(size: 15, weight: .bold))
                                            .foregroundStyle(.black)
                                    }

                                    Spacer(minLength: 0)
                                }

                                monthPicker
                                availabilityLegend

                                TripPlannerAvailabilitySelectionMonth(
                                    month: selectedMonth,
                                    proposals: proposals,
                                    participants: participants,
                                    selectedDates: selectedDates,
                                    participantColors: participantColors,
                                    selectedColor: currentParticipantColor,
                                    onToggleDate: toggleSelectedDate
                                )

                            }
                        }

                        TripPlannerSectionCard(
                            title: String(localized: "trip_planner.availability.by_traveler"),
                            subtitle: proposals.isEmpty
                                ? String(localized: "trip_planner.availability.no_dates_added")
                                : AppNumberFormatting.localizedDigits(
                                    in: String(
                                        format: String(localized: "trip_planner.availability.saved_options_format"),
                                        locale: AppDisplayLocale.current,
                                        proposals.count
                                    )
                                )
                        ) {
                            travelerAvailabilityList
                        }
                    }
                    .padding(.horizontal, Theme.pageHorizontalInset)
                    .padding(.top, 18)
                    .padding(.bottom, 32)
                }
                .scrollIndicators(.hidden)
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            logParticipantResolution("appear")
        }
        .tripPlannerNavigationChrome {
            Button(String(localized: "common.save")) {
                onSave(savedTrip())
                dismiss()
            }
            .foregroundStyle(.black)
            .font(.system(size: 17, weight: .semibold))
        }
    }

    private var availabilityLegend: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(participants.enumerated()), id: \.1.id) { index, participant in
                    TripPlannerAvailabilityParticipantBubble(
                        participant: participant,
                        color: participantColors[participant.id] ?? TripPlannerAvailabilityTheme.color(at: index),
                        isComplete: proposals.contains { $0.participantId == participant.id }
                    )
                }

                TripPlannerAvailabilityEveryoneBubble(
                    isComplete: !participants.isEmpty && participants.allSatisfy { participant in
                        proposals.contains { $0.participantId == participant.id }
                    }
                )
            }
        }
    }

    private var monthPicker: some View {
        HStack(spacing: 10) {
            Button {
                moveSelectedMonth(by: -1)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.black)
                    .frame(width: 38, height: 38)
                    .background(Circle().fill(Color.white.opacity(0.84)))
            }
            .buttonStyle(.plain)

            Spacer()

            Menu {
                ForEach(monthOptions, id: \.self) { month in
                    Button(TripPlannerAvailabilityCalculator.monthTitle(for: month)) {
                        selectedMonth = month
                    }
                }
            } label: {
                Label(TripPlannerAvailabilityCalculator.monthTitle(for: selectedMonth), systemImage: "calendar")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(
                        Capsule()
                            .fill(Color.white.opacity(0.86))
                    )
            }
            .buttonStyle(.plain)

            Spacer()

            Button {
                moveSelectedMonth(by: 1)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.black)
                    .frame(width: 38, height: 38)
                    .background(Circle().fill(Color.white.opacity(0.84)))
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private var travelerAvailabilityList: some View {
        if proposals.isEmpty {
            TripPlannerInfoCard(
                text: String(localized: "trip_planner.availability.no_one_added"),
                systemImage: "calendar.badge.plus"
            )
        } else {
            VStack(spacing: 10) {
                ForEach(Array(groupedProposals().enumerated()), id: \.1.participant.id) { index, group in
                    TripPlannerTravelerAvailabilityRow(
                        participant: group.participant,
                        proposals: group.proposals,
                        color: participantColors[group.participant.id] ?? TripPlannerAvailabilityTheme.color(at: index),
                        isExpanded: expandedTravelerIds.contains(group.participant.id),
                        onToggle: {
                            if expandedTravelerIds.contains(group.participant.id) {
                                expandedTravelerIds.remove(group.participant.id)
                            } else {
                                expandedTravelerIds.insert(group.participant.id)
                            }
                        }
                    )
                }
            }
        }
    }

    private func groupedProposals() -> [(participant: TripPlannerAvailabilityParticipant, proposals: [TripPlannerAvailabilityProposal])] {
        participants.compactMap { participant in
            let matches = proposals.filter { $0.participantId == participant.id }.sorted { $0.startDate < $1.startDate }
            guard !matches.isEmpty else { return nil }
            return (participant, matches)
        }
    }

    private func toggleSelectedDate(_ date: Date) {
        let normalized = Calendar.current.startOfDay(for: date)
        if selectedDates.contains(normalized) {
            selectedDates.remove(normalized)
        } else {
            selectedDates.insert(normalized)
        }
        syncSelectedDatesToProposals()
    }

    private func syncSelectedDatesToProposals() {
        proposals.removeAll {
            $0.participantId == currentParticipantId
                && ($0.kind == .exactDates || $0.kind == .flexibleMonth)
        }
        proposals.append(contentsOf: Self.exactDateProposals(
            from: selectedDates,
            participant: currentParticipant
        ))
        proposals.sort { $0.startDate < $1.startDate }
    }

    private func moveSelectedMonth(by value: Int) {
        if let next = Calendar.current.date(byAdding: .month, value: value, to: selectedMonth) {
            selectedMonth = TripPlannerAvailabilityCalculator.startOfMonth(for: next)
        }
    }

    private func savedTrip() -> TripPlannerTrip {
        TripPlannerTrip(
            id: trip.id,
            createdAt: trip.createdAt,
            title: trip.title,
            notes: trip.notes,
            startDate: trip.startDate,
            endDate: trip.endDate,
            countryIds: trip.countryIds,
            countryNames: trip.countryNames,
            friendIds: trip.friendIds,
            friendNames: trip.friendNames,
            friends: trip.friends,
            ownerId: trip.ownerId,
            ownerSnapshot: trip.effectiveOwnerSnapshot,
            plannerCurrencyCode: trip.plannerCurrencyCode,
            availability: proposals.sorted { $0.startDate < $1.startDate },
            dayPlans: trip.dayPlans,
            overallChecklistItems: trip.overallChecklistItems,
            packingProgressEntries: trip.packingProgressEntries,
            expenses: trip.expenses
        )
    }

    private static func initialSelectedDates(
        from proposals: [TripPlannerAvailabilityProposal],
        currentParticipantId: String
    ) -> Set<Date> {
        selectedDates(from: proposals, currentParticipantId: currentParticipantId)
    }

    private static func editableProposals(
        from proposals: [TripPlannerAvailabilityProposal],
        currentParticipantId: String
    ) -> [TripPlannerAvailabilityProposal] {
        proposals
            .filter { !($0.participantId == currentParticipantId && $0.kind == .flexibleMonth) }
            .sorted { $0.startDate < $1.startDate }
    }

    private static func selectedDates(
        from proposals: [TripPlannerAvailabilityProposal],
        currentParticipantId: String
    ) -> Set<Date> {
        Set(proposals
            .filter { $0.participantId == currentParticipantId && $0.kind == .exactDates }
            .flatMap { dates(from: $0.startDate, through: $0.endDate) })
    }

    private static func exactDateProposals(
        from dates: Set<Date>,
        participant: TripPlannerAvailabilityParticipant
    ) -> [TripPlannerAvailabilityProposal] {
        contiguousRanges(from: dates).map { range in
            TripPlannerAvailabilityProposal(
                participantId: participant.id,
                participantName: participant.name,
                participantUsername: participant.username,
                participantAvatarURL: participant.avatarURL,
                kind: .exactDates,
                startDate: range.start,
                endDate: range.end
            )
        }
    }

    private static func contiguousRanges(from dates: Set<Date>) -> [(start: Date, end: Date)] {
        let calendar = Calendar.current
        let sorted = dates.map { calendar.startOfDay(for: $0) }.sorted()
        guard let first = sorted.first else { return [] }

        var ranges: [(start: Date, end: Date)] = []
        var currentStart = first
        var currentEnd = first

        for date in sorted.dropFirst() {
            let nextDay = calendar.date(byAdding: .day, value: 1, to: currentEnd) ?? currentEnd
            if calendar.isDate(date, inSameDayAs: nextDay) {
                currentEnd = date
            } else {
                ranges.append((currentStart, currentEnd))
                currentStart = date
                currentEnd = date
            }
        }

        ranges.append((currentStart, currentEnd))
        return ranges
    }

    private static func dates(from startDate: Date, through endDate: Date) -> [Date] {
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: startDate)
        let end = calendar.startOfDay(for: endDate)
        guard start <= end else { return [] }

        var dates: [Date] = []
        var current = start
        while current <= end {
            dates.append(current)
            guard let next = calendar.date(byAdding: .day, value: 1, to: current) else { break }
            current = next
        }
        return dates
    }

    private static func currentParticipantID(for trip: TripPlannerTrip, currentUserId: UUID?) -> String {
        if let currentUserId {
            return currentUserId.uuidString
        }
        return trip.ownerId?.uuidString ?? "self"
    }

    private func logParticipantResolution(_ context: String) {
        let participantSummary = participants.map {
            "\($0.id)=\($0.name)"
        }.joined(separator: ",")
        let proposalSummary = proposals.map {
            "\($0.participantId)=\($0.participantName):\($0.kind.rawValue)"
        }.joined(separator: ",")
        TripPlannerDebugLog.probe(
            "TripPlannerAvailabilityEditor.participants",
            "context=\(context) trip=\(TripPlannerDebugLog.tripLabel(trip)) current=\(TripPlannerDebugLog.userLabel(sessionManager.userId)) owner=\(TripPlannerDebugLog.userLabel(trip.ownerId)) ownerSnapshot=\(trip.effectiveOwnerSnapshot?.displayName ?? "nil") friends=\(trip.friends.map { "\($0.id.uuidString)=\($0.displayName)" }.joined(separator: ",")) participants=\(participantSummary) proposals=\(proposalSummary)"
        )
    }
}

private struct TripPlannerBestMatchHero: View {
    let overlap: TripPlannerAvailabilityOverlap

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: overlap.isFullMatch ? "sparkles" : "calendar.badge.clock")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(TripPlannerAvailabilityTheme.ink)
                    .frame(width: 42, height: 42)
                    .background(Circle().fill(Color.white.opacity(0.78)))

                VStack(alignment: .leading, spacing: 2) {
                    Text("trip_planner.availability.suggested_window")
                        .font(.system(size: 9, weight: .black, design: .rounded))
                        .textCase(.uppercase)
                        .foregroundStyle(TripPlannerAvailabilityTheme.ink.opacity(0.48))

                    Text(TripPlannerDateFormatter.rangeText(start: overlap.startDate, end: displayEndDate) ?? String(localized: "trip_planner.availability.shared_window"))
                        .font(.system(size: 24, weight: .black, design: .rounded))
                        .foregroundStyle(TripPlannerAvailabilityTheme.ink)
                        .lineLimit(2)
                        .minimumScaleFactor(0.76)
                }

                Spacer()
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(red: 0.91, green: 0.84, blue: 0.64).opacity(0.78))
        )
    }

    private var displayEndDate: Date {
        Calendar.current.date(byAdding: .day, value: -1, to: overlap.endDate) ?? overlap.endDate
    }
}

private struct TripPlannerAvailabilityParticipantBubble: View {
    let participant: TripPlannerAvailabilityParticipant
    let color: Color
    let isComplete: Bool

    var body: some View {
        HStack(spacing: 7) {
            if isComplete {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .black))
                    .foregroundStyle(.white)
                    .frame(width: 16, height: 16)
                    .background(Circle().fill(color.opacity(0.72)))
            } else {
                Circle()
                    .fill(color)
                    .frame(width: 9, height: 9)
            }

            Text(participant.name)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(isComplete ? .white : TripPlannerAvailabilityTheme.ink)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            Capsule()
                .fill(isComplete ? color : Color.white.opacity(0.82))
        )
    }
}

private struct TripPlannerAvailabilityEveryoneBubble: View {
    let isComplete: Bool

    var body: some View {
        HStack(spacing: 7) {
            if isComplete {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .black))
                    .foregroundStyle(TripPlannerAvailabilityTheme.goldDeep)
                    .frame(width: 16, height: 16)
                    .background(Circle().fill(Color.white.opacity(0.72)))
            } else {
                Circle()
                    .fill(TripPlannerAvailabilityTheme.gold)
                    .frame(width: 9, height: 9)
            }

            Text("trip_planner.availability.everyone")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(TripPlannerAvailabilityTheme.ink)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            Capsule()
                .fill(isComplete ? TripPlannerAvailabilityTheme.gold : Color.white.opacity(0.82))
                .overlay(
                    Capsule()
                        .stroke(isComplete ? TripPlannerAvailabilityTheme.goldDeep.opacity(0.34) : Color.clear, lineWidth: 1)
                )
        )
    }
}

private struct TripPlannerAvailabilitySelectionMonth: View {
    let month: Date
    let proposals: [TripPlannerAvailabilityProposal]
    let participants: [TripPlannerAvailabilityParticipant]
    let selectedDates: Set<Date>
    let participantColors: [String: Color]
    let selectedColor: Color
    let onToggleDate: (Date) -> Void

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 7)

    private var daySlots: [Date?] {
        TripPlannerAvailabilityCalculator.daySlots(for: month)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(TripPlannerAvailabilityCalculator.monthTitle(for: month))
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(TripPlannerAvailabilityTheme.ink)

                Spacer()
            }

            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(TripPlannerAvailabilityCalculator.weekdaySymbols(), id: \.self) { symbol in
                    Text(symbol)
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(TripPlannerAvailabilityTheme.ink.opacity(0.55))
                        .frame(maxWidth: .infinity)
                }

                ForEach(Array(daySlots.enumerated()), id: \.offset) { _, day in
                    if let day {
                        TripPlannerAvailabilitySelectionDayCell(
                            date: day,
                            month: month,
                            selectedDates: selectedDates,
                            availableColors: availableColors(on: day),
                            participantCount: participants.count,
                            selectedColor: selectedColor,
                            onTap: { onToggleDate(day) }
                        )
                    } else {
                        Color.clear
                            .frame(height: 44)
                    }
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white.opacity(0.72))
        )
    }

    private func availableColors(on date: Date) -> [Color] {
        participants.enumerated().compactMap { index, participant in
            let isAvailable = proposals.contains { proposal in
                proposal.participantId == participant.id
                    && TripPlannerAvailabilityCalculator.includes(date: date, in: proposal)
            }
            guard isAvailable else { return nil }
            return participantColors[participant.id] ?? TripPlannerAvailabilityTheme.color(at: index)
        }
    }
}

private struct TripPlannerAvailabilitySelectionDayCell: View {
    let date: Date
    let month: Date
    let selectedDates: Set<Date>
    let availableColors: [Color]
    let participantCount: Int
    let selectedColor: Color
    let onTap: () -> Void

    private var isSelected: Bool {
        selectedDates.contains(Calendar.current.startOfDay(for: date))
    }

    private var inMonth: Bool {
        Calendar.current.isDate(date, equalTo: month, toGranularity: .month)
    }

    private var isSharedDay: Bool {
        participantCount > 0 && availableColors.count == participantCount
    }

    var body: some View {
        Button(action: onTap) {
            VStack(spacing: 3) {
                Text("\(Calendar.current.component(.day, from: date))")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(TripPlannerAvailabilityTheme.ink)

                HStack(spacing: 2) {
                    ForEach(Array(availableColors.prefix(4).enumerated()), id: \.offset) { _, color in
                        Circle()
                            .fill(color)
                            .frame(width: 5, height: 5)
                    }
                }
                .frame(height: 8)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(backgroundColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(borderColor, lineWidth: isSelected ? 2 : 1)
            )
            .overlay(alignment: .topTrailing) {
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 7, weight: .black))
                        .foregroundStyle(.white)
                        .frame(width: 14, height: 14)
                        .background(Circle().fill(selectedColor))
                        .offset(x: 4, y: -4)
                }
            }
            .opacity(inMonth ? 1 : 0.32)
        }
        .buttonStyle(.plain)
    }

    private var backgroundColor: Color {
        if isSharedDay {
            return TripPlannerAvailabilityTheme.gold
        }
        if isSelected {
            return selectedColor.opacity(0.18)
        }
        if !availableColors.isEmpty {
            return Color.white.opacity(0.94)
        }
        return Color.white.opacity(0.48)
    }

    private var borderColor: Color {
        if isSelected {
            return selectedColor
        }
        if isSharedDay {
            return TripPlannerAvailabilityTheme.goldDeep.opacity(0.34)
        }
        return TripPlannerAvailabilityTheme.ink.opacity(0.08)
    }
}

private struct TripPlannerAvailabilityMatchCard: View {
    let rank: Int
    let overlap: TripPlannerAvailabilityOverlap

    var body: some View {
        HStack(spacing: 12) {
            Text("\(rank)")
                .font(.system(size: 15, weight: .black, design: .rounded))
                .foregroundStyle(TripPlannerAvailabilityTheme.ink)
                .frame(width: 34, height: 34)
                .background(Circle().fill(TripPlannerAvailabilityTheme.gold))

            VStack(alignment: .leading, spacing: 4) {
                Text(TripPlannerDateFormatter.rangeText(start: overlap.startDate, end: displayEndDate) ?? String(localized: "trip_planner.availability.shared_window"))
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(TripPlannerAvailabilityTheme.ink)

                if overlap.isFullMatch {
                    Text("trip_planner.availability.everyone_available")
                        .font(.system(size: 12))
                        .foregroundStyle(TripPlannerAvailabilityTheme.ink.opacity(0.64))
                }
            }

            Spacer()
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(overlap.isFullMatch ? Color(red: 0.91, green: 0.84, blue: 0.64).opacity(0.72) : Color.white.opacity(0.72))
        )
    }

    private var displayEndDate: Date {
        Calendar.current.date(byAdding: .day, value: -1, to: overlap.endDate) ?? overlap.endDate
    }
}

private struct TripPlannerTravelerAvailabilityRow: View {
    let participant: TripPlannerAvailabilityParticipant
    let proposals: [TripPlannerAvailabilityProposal]
    let color: Color
    let isExpanded: Bool
    let onToggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: onToggle) {
                HStack(spacing: 10) {
                    Circle()
                        .fill(color)
                        .frame(width: 10, height: 10)

                    TripPlannerAvatarView(
                        name: participant.name,
                        username: participant.username ?? participant.name,
                        avatarURL: participant.avatarURL,
                        size: 34
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        Text(participant.name)
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.black)

                        Text("\(proposals.count) option\(proposals.count == 1 ? "" : "s")")
                            .font(.caption)
                            .foregroundStyle(.black.opacity(0.62))
                    }

                    Spacer()

                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.black.opacity(0.6))
                }
            }
            .buttonStyle(.plain)

            if isExpanded {
                ForEach(proposals) { proposal in
                    HStack(spacing: 10) {
                        TripPlannerProposalChip(proposal: proposal, color: color)

                        Spacer()
                    }
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white.opacity(0.72))
        )
    }
}

private struct TripPlannerCountriesEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var bucketListStore: BucketListStore

    let trip: TripPlannerTrip
    let onSave: (TripPlannerTrip) -> Void

    @State private var sharedBucketCountryIds: Set<String> = []
    @State private var countries: [Country] = []
    @State private var selectedCountryIds: Set<String>
    @State private var searchText = ""
    @State private var isLoading = true
    @State private var showingAllRecommendations = false

    private let profileService = ProfileService(supabase: SupabaseManager.shared)

    init(trip: TripPlannerTrip, onSave: @escaping (TripPlannerTrip) -> Void) {
        self.trip = trip
        self.onSave = onSave
        _selectedCountryIds = State(initialValue: Set(trip.countryIds))
    }

    private var fallbackTripCountries: [Country] {
        trip.countryIds.enumerated().map { index, id in
            let savedName = trip.countryNames.indices.contains(index) ? trip.countryNames[index] : CountrySelectionFormatter.localizedName(for: id)
            return Country(
                iso2: id,
                name: savedName,
                score: nil
            )
        }
    }

    private var allKnownCountries: [Country] {
        var merged: [String: Country] = Dictionary(
            uniqueKeysWithValues: fallbackTripCountries.map { ($0.id, $0) }
        )

        for country in countries {
            merged[country.id] = country
        }

        return Array(merged.values)
    }

    private var selectedCountries: [Country] {
        allKnownCountries
            .filter { selectedCountryIds.contains($0.id) }
            .sorted { lhs, rhs in
                let lhsIndex = trip.countryIds.firstIndex(of: lhs.id) ?? Int.max
                let rhsIndex = trip.countryIds.firstIndex(of: rhs.id) ?? Int.max
                if lhsIndex != rhsIndex {
                    return lhsIndex < rhsIndex
                }
                return lhs.localizedDisplayName.localizedCaseInsensitiveCompare(rhs.localizedDisplayName) == .orderedAscending
            }
    }

    private var visibleCountries: [Country] {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedSearch = trimmed.normalizedSearchKey
        let filtered = allKnownCountries.filter { country in
            guard !trimmed.isEmpty else { return true }
            return country.localizedSearchableNames.contains {
                $0.normalizedSearchKey.contains(normalizedSearch)
            }
                || country.id.localizedCaseInsensitiveContains(trimmed)
        }
        return filtered.sorted { $0.localizedDisplayName.localizedCaseInsensitiveCompare($1.localizedDisplayName) == .orderedAscending }
    }

    private var sharedBucketCountries: [Country] {
        allKnownCountries
            .filter { sharedBucketCountryIds.contains($0.id) }
            .sorted { $0.localizedDisplayName.localizedCaseInsensitiveCompare($1.localizedDisplayName) == .orderedAscending }
    }

    private var recommendationMonth: Int? {
        guard let startDate = trip.startDate else { return nil }
        return Calendar.current.component(.month, from: startDate)
    }

    private var recommendedCountries: [Country] {
        let selectedRegions = Set(selectedCountries.compactMap(\.region))
        let selectedSubregions = Set(selectedCountries.compactMap(\.subregion))
        let selectedIDs = Set(selectedCountries.map(\.id))

        return allKnownCountries
            .filter { !selectedIDs.contains($0.id) }
            .filter { country in
                if selectedRegions.isEmpty && selectedSubregions.isEmpty {
                    return true
                }
                return selectedRegions.contains(country.region ?? "")
                    || selectedSubregions.contains(country.subregion ?? "")
            }
            .map { country in
                (country: country, score: recommendationScore(for: country))
            }
            .filter { $0.score > 0 }
            .sorted { lhs, rhs in
                if lhs.score != rhs.score {
                    return lhs.score > rhs.score
                }
                return lhs.country.localizedDisplayName.localizedCaseInsensitiveCompare(rhs.country.localizedDisplayName) == .orderedAscending
            }
            .map(\.country)
    }

    private var visibleRecommendedCountries: [Country] {
        showingAllRecommendations ? recommendedCountries : Array(recommendedCountries.prefix(2))
    }

    var body: some View {
        ZStack {
            Theme.pageBackground("travel2")
                .ignoresSafeArea()

            VStack(spacing: 0) {
                Theme.titleBanner(String(localized: "trip_planner.countries.title"))

                if isLoading {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("trip_planner.countries.loading")
                            .foregroundStyle(.black)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        VStack(spacing: 18) {
                            TripPlannerSectionCard(
                                title: String(localized: "trip_planner.countries.included_title"),
                                subtitle: String(localized: "trip_planner.countries.included_subtitle")
                            ) {
                                if !selectedCountries.isEmpty {
                                    VStack(alignment: .leading, spacing: 10) {
                                        Text(String(localized: "trip_planner.countries.included_title"))
                                            .font(.system(size: 15, weight: .bold))
                                            .foregroundStyle(.black)

                                        TripPlannerChipGrid(
                                            items: selectedCountries.map { country in
                                                TripPlannerChipItem(
                                                    id: country.id,
                                                    title: "\(country.flagEmoji) \(country.localizedDisplayName)",
                                                    isSelected: true
                                                )
                                            },
                                            onTap: { item in
                                                toggle(item.id)
                                            }
                                        )
                                    }
                                }

                                if !sharedBucketCountries.isEmpty {
                                    VStack(alignment: .leading, spacing: 10) {
                                        HStack {
                                            Text("trip_planner.countries.mutual_bucket_list")
                                                .font(.system(size: 15, weight: .bold))
                                                .foregroundStyle(.black)

                                                Spacer()

                                            Button("trip_planner.add_all") {
                                                selectedCountryIds.formUnion(sharedBucketCountryIds)
                                            }
                                            .font(.system(size: 13, weight: .bold))
                                            .foregroundStyle(.black)
                                        }

                                        TripPlannerChipGrid(
                                            items: sharedBucketCountries.map { country in
                                                TripPlannerChipItem(
                                                    id: country.id,
                                                    title: "\(country.flagEmoji) \(country.localizedDisplayName)",
                                                    isSelected: selectedCountryIds.contains(country.id)
                                                )
                                            },
                                            onTap: { item in
                                                toggle(item.id)
                                            }
                                        )
                                    }
                                }

                                if !recommendedCountries.isEmpty {
                                    VStack(alignment: .leading, spacing: 10) {
                                        HStack {
                                            Text("trip_planner.recommendations.title")
                                                .font(.system(size: 15, weight: .bold))
                                                .foregroundStyle(.black)

                                            Spacer()

                                            if recommendedCountries.count > 2 {
                                                Button(showingAllRecommendations ? String(localized: "trip_planner.recommendations.show_less") : String(localized: "trip_planner.recommendations.show_more")) {
                                                    showingAllRecommendations.toggle()
                                                }
                                                .font(.system(size: 13, weight: .bold))
                                                .foregroundStyle(.black)
                                            }
                                        }

                                        Text(recommendationSubtitle)
                                            .font(.system(size: 13))
                                            .foregroundStyle(.black.opacity(0.62))

                                        TripPlannerChipGrid(
                                            items: visibleRecommendedCountries.map { country in
                                                TripPlannerChipItem(
                                                    id: country.id,
                                                    title: "\(country.flagEmoji) \(country.localizedDisplayName)",
                                                    isSelected: selectedCountryIds.contains(country.id)
                                                )
                                            },
                                            onTap: { item in
                                                toggle(item.id)
                                            }
                                        )
                                    }
                                }

                                TripPlannerTextInput(
                                    title: String(localized: "trip_planner.countries.search_title"),
                                    text: $searchText,
                                    placeholder: String(localized: "trip_planner.countries.search_placeholder")
                                )

                                TripPlannerCountryList(
                                    countries: visibleCountries,
                                    selectedIds: selectedCountryIds,
                                    bucketIds: bucketListStore.ids,
                                    sharedIds: [],
                                    onTap: toggle
                                )
                            }
                            .padding(.horizontal, Theme.pageHorizontalInset)
                            .padding(.top, 18)
                            .padding(.bottom, 32)
                        }
                    }
                    .scrollIndicators(.hidden)
                }
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .tripPlannerNavigationChrome {
            Button(String(localized: "common.save")) {
                let selectedCountries = self.selectedCountries

                onSave(
                    TripPlannerTrip(
                        id: trip.id,
                        createdAt: trip.createdAt,
                        title: trip.title,
                        notes: trip.notes,
                        startDate: trip.startDate,
                        endDate: trip.endDate,
                        countryIds: selectedCountries.map(\.id),
                        countryNames: selectedCountries.map(\.name),
                        friendIds: trip.friendIds,
                        friendNames: trip.friendNames,
                        friends: trip.friends,
                        ownerId: trip.ownerId,
                        ownerSnapshot: trip.effectiveOwnerSnapshot,
                        plannerCurrencyCode: trip.plannerCurrencyCode,
                        availability: trip.availability,
                        dayPlans: TripPlannerDayPlanBuilder.syncedDayPlans(
                            existingPlans: trip.dayPlans,
                            startDate: trip.startDate,
                            endDate: trip.endDate,
                            countries: selectedCountries.map { ($0.id, $0.name) }
                        ),
                        overallChecklistItems: trip.overallChecklistItems,
                        packingProgressEntries: trip.packingProgressEntries,
                        expenses: trip.expenses
                    )
                )
                dismiss()
            }
            .foregroundStyle(.black)
            .font(.system(size: 17, weight: .semibold))
        }
        .task {
            await loadCountries()
        }
    }

    @MainActor
    private func loadCountries() async {
        if let cached = CountryAPI.loadCachedCountries(), !cached.isEmpty {
            countries = cached
        }

        await loadSharedBucketCountries()

        if let fresh = await CountryAPI.refreshCountriesIfNeeded(minInterval: 60), !fresh.isEmpty {
            countries = fresh
        }

        countries.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        isLoading = false
    }

    @MainActor
    private func loadSharedBucketCountries() async {
        guard !trip.friendIds.isEmpty else {
            sharedBucketCountryIds = []
            return
        }

        let bucketResults = await withTaskGroup(of: Set<String>?.self, returning: [Set<String>?].self) { group in
            for friendId in trip.friendIds {
                group.addTask {
                    try? await profileService.fetchBucketListCountries(userId: friendId)
                }
            }

            var results: [Set<String>?] = []
            for await result in group {
                results.append(result)
            }
            return results
        }

        guard bucketResults.allSatisfy({ $0 != nil }) else {
            sharedBucketCountryIds = []
            return
        }

        var intersection = bucketListStore.ids
        for friendBucketIds in bucketResults.compactMap({ $0 }) {
            intersection.formIntersection(friendBucketIds)
        }

        sharedBucketCountryIds = intersection
    }

    private func toggle(_ id: String) {
        if selectedCountryIds.contains(id) {
            selectedCountryIds.remove(id)
        } else {
            selectedCountryIds.insert(id)
        }
    }

    private func recommendationScore(for country: Country) -> Int {
        let seasonalityScore = country.resolvedSeasonalityScore(for: recommendationMonth) ?? country.seasonalityScore ?? 0
        let selectedCountries = countries.filter { selectedCountryIds.contains($0.id) }
        let sharesSubregion = selectedCountries.contains { $0.subregion == country.subregion && country.subregion != nil }
        let sharesRegion = selectedCountries.contains { $0.region == country.region && country.region != nil }
        let regionBoost = sharesSubregion ? 20 : (sharesRegion ? 10 : 0)
        return seasonalityScore + regionBoost
    }

    private var recommendationSubtitle: String {
        if let recommendationMonth {
            let formatter = DateFormatter()
            formatter.locale = AppDisplayLocale.current
            let monthName = formatter.monthSymbols[recommendationMonth - 1]
            return String(
                format: String(localized: "trip_planner.country_picker.recommendation_month_subtitle"),
                locale: AppDisplayLocale.current,
                monthName
            )
        }
        return String(localized: "trip_planner.country_picker.recommendation_subtitle")
    }
}

private struct TripPlannerItineraryPreview: View {
    let trip: TripPlannerTrip

    private var normalizedPlans: [TripPlannerDayPlan] {
        TripPlannerDayPlanBuilder.syncedDayPlans(
            existingPlans: trip.dayPlans,
            startDate: trip.startDate,
            endDate: trip.endDate,
            countries: zip(trip.countryIds, trip.countryNames).map { ($0, $1) }
        )
    }

    var body: some View {
        if normalizedPlans.isEmpty {
            TripPlannerInfoCard(
                text: String(localized: "trip_planner.itinerary.preview_empty"),
                systemImage: "calendar.badge.plus"
            )
        } else {
            VStack(spacing: 10) {
                ForEach(Array(normalizedPlans.prefix(4))) { plan in
                    TripPlannerDayPlanRow(plan: plan)
                }

                if normalizedPlans.count > 4 {
                    TripPlannerInfoCard(
                        text: String(
                            format: String(localized: "trip_planner.itinerary.more_days"),
                            locale: AppDisplayLocale.current,
                            normalizedPlans.count - 4
                        ),
                        systemImage: "ellipsis.circle.fill"
                    )
                }
            }
        }
    }
}

private struct TripPlannerItineraryEditorView: View {
    @Environment(\.dismiss) private var dismiss

    let trip: TripPlannerTrip
    let onSave: (TripPlannerTrip) -> Void

    @State private var dayPlans: [TripPlannerDayPlan]

    init(trip: TripPlannerTrip, onSave: @escaping (TripPlannerTrip) -> Void) {
        self.trip = trip
        self.onSave = onSave
        _dayPlans = State(initialValue: TripPlannerDayPlanBuilder.syncedDayPlans(
            existingPlans: trip.dayPlans,
            startDate: trip.startDate,
            endDate: trip.endDate,
            countries: zip(trip.countryIds, trip.countryNames).map { ($0, $1) }
        ))
    }

    private var countryOptions: [(id: String, name: String)] {
        zip(trip.countryIds, trip.countryNames).map { ($0, $1) }
    }

    var body: some View {
        ZStack {
            Theme.pageBackground("travel2")
                .ignoresSafeArea()

            VStack(spacing: 0) {
                Theme.titleBanner(String(localized: "trip_planner.itinerary.title"))

                ScrollView {
                    VStack(spacing: 18) {
                        TripPlannerSectionCard(
                            title: String(localized: "trip_planner.itinerary.day_by_day_title"),
                            subtitle: String(localized: "trip_planner.itinerary.day_by_day_subtitle")
                        ) {
                            VStack(spacing: 10) {
                                ForEach(dayPlans.indices, id: \.self) { index in
                                    TripPlannerDayPlanEditorRow(
                                        plan: binding(for: index),
                                        countryOptions: countryOptions,
                                        previousPlan: index > 0 ? dayPlans[index - 1] : nil,
                                        nextPlan: index + 1 < dayPlans.count ? dayPlans[index + 1] : nil
                                    )
                                }
                            }
                        }
                        .padding(.horizontal, Theme.pageHorizontalInset)
                        .padding(.top, 18)
                        .padding(.bottom, 32)
                    }
                }
                .scrollIndicators(.hidden)
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .tripPlannerNavigationChrome {
            Button(String(localized: "common.save")) {
                onSave(
                    TripPlannerTrip(
                        id: trip.id,
                        createdAt: trip.createdAt,
                        title: trip.title,
                        notes: trip.notes,
                        startDate: trip.startDate,
                        endDate: trip.endDate,
                        countryIds: trip.countryIds,
                        countryNames: trip.countryNames,
                        friendIds: trip.friendIds,
                        friendNames: trip.friendNames,
                        friends: trip.friends,
                        ownerId: trip.ownerId,
                        ownerSnapshot: trip.effectiveOwnerSnapshot,
                        plannerCurrencyCode: trip.plannerCurrencyCode,
                        availability: trip.availability,
                        dayPlans: normalizedDayPlans(),
                        overallChecklistItems: trip.overallChecklistItems,
                        packingProgressEntries: trip.packingProgressEntries,
                        expenses: trip.expenses
                    )
                )
                dismiss()
            }
            .foregroundStyle(.black)
            .font(.system(size: 17, weight: .semibold))
        }
    }

    private func binding(for index: Int) -> Binding<TripPlannerDayPlan> {
        Binding(
            get: { dayPlans[index] },
            set: { newValue in
                dayPlans[index] = newValue
            }
        )
    }

    private func normalizedDayPlans() -> [TripPlannerDayPlan] {
        dayPlans.sorted { $0.date < $1.date }.map { plan in
            if plan.kind == .travel {
                return TripPlannerDayPlan(
                    id: plan.id,
                    date: plan.date,
                    kind: .travel,
                    checklistItems: TripPlannerDayPlanBuilder.syncedChecklistItems(plan.checklistItems, dayKind: .travel)
                )
            }

            let matchingCountry = countryOptions.first { $0.id == plan.countryId } ?? countryOptions.first
            return TripPlannerDayPlan(
                id: plan.id,
                date: plan.date,
                kind: matchingCountry == nil ? .travel : .country,
                countryId: matchingCountry?.id,
                countryName: matchingCountry?.name,
                checklistItems: TripPlannerDayPlanBuilder.syncedChecklistItems(plan.checklistItems, dayKind: .country)
            )
        }
    }
}

private struct TripPlannerDayPlanEditorRow: View {
    @Binding var plan: TripPlannerDayPlan
    let countryOptions: [(id: String, name: String)]
    let previousPlan: TripPlannerDayPlan?
    let nextPlan: TripPlannerDayPlan?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker(String(localized: "trip_planner.itinerary.type"), selection: kindBinding) {
                Text("trip_planner.itinerary.country").tag(TripPlannerDayPlanKind.country)
                Text("trip_planner.itinerary.travel").tag(TripPlannerDayPlanKind.travel)
            }
            .pickerStyle(.segmented)

            if plan.kind == .country {
                Menu {
                    ForEach(countryOptions, id: \.id) { option in
                        Button {
                            countryBinding.wrappedValue = option.id
                        } label: {
                            Text(countryLabel(for: option.id, name: option.name))
                        }
                    }
                } label: {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("trip_planner.route.stay_in")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.black.opacity(0.58))

                            Text(selectedCountryLabel)
                                .font(.system(size: 15, weight: .bold))
                                .foregroundStyle(.black)
                        }

                        Spacer(minLength: 0)

                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.black.opacity(0.52))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.white.opacity(0.82))
                )
            } else {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("trip_planner.route.travel_route")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.black.opacity(0.58))

                        HStack(spacing: 8) {
                            Text(travelOriginLabel)
                                .font(.system(size: 15, weight: .bold))
                                .foregroundStyle(.black)
                                .lineLimit(1)

                            Image(systemName: "arrow.right")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(.black.opacity(0.55))

                            Text(travelDestinationLabel)
                                .font(.system(size: 15, weight: .bold))
                                .foregroundStyle(.black)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 0)

                    Image(systemName: "airplane")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.black.opacity(0.58))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.white.opacity(0.82))
                )
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white.opacity(0.72))
        )
    }

    private var kindBinding: Binding<TripPlannerDayPlanKind> {
        Binding(
            get: { plan.kind },
            set: { newKind in
                let syncedChecklistItems = TripPlannerDayPlanBuilder.syncedChecklistItems(
                    plan.checklistItems,
                    dayKind: newKind
                )

                if newKind == .travel {
                    plan = TripPlannerDayPlan(
                        id: plan.id,
                        date: plan.date,
                        kind: .travel,
                        checklistItems: syncedChecklistItems
                    )
                } else {
                    let country = preferredCountryOption
                    plan = TripPlannerDayPlan(
                        id: plan.id,
                        date: plan.date,
                        kind: .country,
                        countryId: country?.id,
                        countryName: country?.name,
                        checklistItems: syncedChecklistItems
                    )
                }
            }
        )
    }

    private var countryBinding: Binding<String?> {
        Binding(
            get: { plan.countryId ?? preferredCountryOption?.id },
            set: { newCountryID in
                let country = countryOptions.first { $0.id == newCountryID } ?? preferredCountryOption
                plan = TripPlannerDayPlan(
                    id: plan.id,
                    date: plan.date,
                    kind: country == nil ? .travel : .country,
                    countryId: country?.id,
                    countryName: country?.name,
                    checklistItems: plan.checklistItems
                )
            }
        )
    }

    private var selectedCountryLabel: String {
        let option = countryOptions.first { $0.id == (plan.countryId ?? preferredCountryOption?.id) } ?? preferredCountryOption
        guard let option else { return String(localized: "trip_planner.itinerary.select_country") }
        return countryLabel(for: option.id, name: option.name)
    }

    private var preferredCountryOption: (id: String, name: String)? {
        if let countryId = plan.countryId,
           let matchingOption = countryOptions.first(where: { $0.id == countryId }) {
            return matchingOption
        }

        if let previousCountryId = previousPlan?.countryId,
           let matchingPreviousOption = countryOptions.first(where: { $0.id == previousCountryId }) {
            return matchingPreviousOption
        }

        return countryOptions.first
    }

    private var travelOriginLabel: String {
        travelEndpointLabel(from: previousPlan) ?? String(localized: "trip_planner.itinerary.home")
    }

    private var travelDestinationLabel: String {
        travelEndpointLabel(from: nextPlan) ?? String(localized: "trip_planner.itinerary.home")
    }

    private func travelEndpointLabel(from plan: TripPlannerDayPlan?) -> String? {
        guard let plan, plan.kind == .country else { return nil }
        let option = countryOptions.first { $0.id == plan.countryId }
        let id = option?.id ?? plan.countryId
        let name = option?.name ?? plan.countryName
        guard let id, let name else { return nil }
        return countryLabel(for: id, name: name)
    }

    private func countryLabel(for id: String, name: String) -> String {
        "\(id.flagEmoji) \(name)"
    }
}

private struct TripPlannerDayPlanRow: View {
    let plan: TripPlannerDayPlan

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(AppDateFormatting.dateString(from: plan.date, template: "EEE MMM d"))
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.black)

                Text(labelText)
                    .font(.system(size: 14))
                    .foregroundStyle(.black.opacity(0.74))
            }

            Spacer()
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white.opacity(0.78))
        )
    }

    private var labelText: String {
        if plan.kind == .travel {
            return String(localized: "trip_planner.itinerary.travel_day")
        }
        return plan.countryName ?? String(localized: "trip_planner.itinerary.country_day")
    }
}

private struct TripPlannerChecklistPreviewEntry: Identifiable {
    let id: UUID
    let title: String
    let subtitle: String
    let isCompleted: Bool
    let completedByName: String?
}

private struct TripPlannerChecklistPreviewSection: View {
    let trip: TripPlannerTrip
    let countries: [Country]
    let groupVisaNeeds: [TripPlannerTravelerVisaNeed]

    private var overallItems: [TripPlannerChecklistItem] {
        TripPlannerChecklistBuilder.syncedOverallChecklistItems(
            existingItems: trip.overallChecklistItems,
            countries: countries,
            groupVisaNeeds: groupVisaNeeds
        )
    }

    private var dayPlans: [TripPlannerDayPlan] {
        TripPlannerDayPlanBuilder.syncedDayPlans(
            existingPlans: trip.dayPlans,
            startDate: trip.startDate,
            endDate: trip.endDate,
            countries: zip(trip.countryIds, trip.countryNames).map { ($0, $1) }
        )
    }

    private var previewEntries: [TripPlannerChecklistPreviewEntry] {
        let overall = overallItems
            .filter { $0.category != .packing }
            .map {
            TripPlannerChecklistPreviewEntry(
                id: $0.id,
                title: $0.title,
                subtitle: $0.category == .visa ? String(localized: "trip_planner.checklist.preview.visas") : String(localized: "trip_planner.checklist.preview.trip_prep"),
                isCompleted: $0.isCompleted,
                completedByName: $0.completedByName
            )
        }

        let daily = dayPlans.flatMap { plan in
            plan.checklistItems.map {
                TripPlannerChecklistPreviewEntry(
                    id: $0.id,
                    title: $0.title,
                    subtitle: AppDateFormatting.dateString(from: plan.date, template: "EEE MMM d"),
                    isCompleted: $0.isCompleted,
                    completedByName: $0.completedByName
                )
            }
        }

        return overall + daily
    }

    private var completedCount: Int {
        previewEntries.filter(\.isCompleted).count
    }

    var body: some View {
        if previewEntries.isEmpty {
            TripPlannerInfoCard(
                text: String(localized: "trip_planner.checklist.preview.empty"),
                systemImage: "checklist"
            )
        } else {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    TripPlannerStatPill(
                        title: String(localized: "trip_planner.checklist.preview.progress"),
                        value: "\(completedCount)/\(previewEntries.count)",
                        detail: completedCount == previewEntries.count ? String(localized: "trip_planner.checklist.preview.everything_checked") : String(localized: "trip_planner.checklist.preview.tasks_completed")
                    )

                    TripPlannerStatPill(
                        title: String(localized: "trip_planner.checklist.preview.open_items"),
                        value: "\(max(previewEntries.count - completedCount, 0))",
                        detail: overallItems.contains(where: { $0.category == .visa }) ? String(localized: "trip_planner.checklist.preview.includes_visas") : String(localized: "trip_planner.checklist.preview.daily_prep_only")
                    )
                }
            }
        }
    }
}

private struct TripPlannerAppsToDownloadView: View {
    let guides: [TripPlannerCountryRideAppGuide]

    var body: some View {
        ZStack {
            Theme.pageBackground("travel2")
                .ignoresSafeArea()

            VStack(spacing: 0) {
                Theme.titleBanner(String(localized: "trip_planner.apps_to_download.title"))

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        TripPlannerInfoCard(
                            text: String(localized: "trip_planner.apps_to_download.intro"),
                            systemImage: "car.fill"
                        )

                        if guides.isEmpty {
                            TripPlannerInfoCard(
                                text: String(localized: "trip_planner.apps_to_download.empty"),
                                systemImage: "plus.circle"
                            )
                        } else {
                            ForEach(guides) { guide in
                                TripPlannerRideAppCountryCard(guide: guide)
                            }
                        }
                    }
                    .padding(.horizontal, Theme.pageHorizontalInset)
                    .padding(.top, 18)
                    .padding(.bottom, 32)
                }
                .scrollIndicators(.hidden)
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct TripPlannerRideAppCountryCard: View {
    let guide: TripPlannerCountryRideAppGuide

    var body: some View {
        TripPlannerSectionCard(
            title: guide.countryName,
            subtitle: guide.apps.isEmpty
                ? String(localized: "trip_planner.apps_to_download.no_confident_match")
                : String(format: String(localized: guide.apps.count == 1 ? "trip_planner.apps_to_download.app_count_singular" : "trip_planner.apps_to_download.app_count_plural"), locale: AppDisplayLocale.current, guide.apps.count)
        ) {
            VStack(alignment: .leading, spacing: 12) {
                if guide.apps.isEmpty {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "questionmark.app")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.black.opacity(0.52))
                            .padding(.top, 1)

                        Text(String(
                            format: String(localized: "trip_planner.apps_to_download.no_starter_app_format"),
                            locale: AppDisplayLocale.current,
                            guide.countryName
                        ))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.black.opacity(0.68))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(Color.white.opacity(0.56))
                    )
                } else {
                    ForEach(guide.apps) { app in
                        TripPlannerRideAppRow(app: app)
                    }
                }
            }
        }
    }
}

private struct TripPlannerRideAppRow: View {
    let app: TripPlannerRideApp
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                TripPlannerRideAppIcon(url: app.iconURL)

                Text(app.name)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.black)
                    .lineLimit(1)

                Spacer(minLength: 0)

                if let appStoreURL = app.appStoreURL {
                    Button {
                        openAppStore(primaryURL: app.appStoreLaunchURL, fallbackURL: appStoreURL)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.down.app.fill")
                                .font(.system(size: 12, weight: .bold))
                            Text("trip_planner.apps_to_download.app_store")
                                .font(.system(size: 12, weight: .bold))
                        }
                        .foregroundStyle(Color(red: 0.20, green: 0.39, blue: 0.30))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            Capsule()
                                .fill(Color.white.opacity(0.74))
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            Text(app.note)
                .font(.system(size: 13))
                .foregroundStyle(.black.opacity(0.68))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white.opacity(0.72))
        )
    }

    private func openAppStore(primaryURL: URL?, fallbackURL: URL) {
        guard let primaryURL else {
            openURL(fallbackURL)
            return
        }

        openURL(primaryURL) { accepted in
            if !accepted {
                openURL(fallbackURL)
            }
        }
    }
}

private struct TripPlannerRideAppIcon: View {
    let url: URL?

    var body: some View {
        Group {
            if let url {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .scaledToFill()
                    default:
                        fallbackIcon
                    }
                }
            } else {
                fallbackIcon
            }
        }
        .frame(width: 38, height: 38)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(.black.opacity(0.08), lineWidth: 1)
        )
    }

    private var fallbackIcon: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color(red: 0.22, green: 0.45, blue: 0.34).opacity(0.14))
            Image(systemName: "car.fill")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(Color(red: 0.22, green: 0.45, blue: 0.34))
        }
    }
}

private struct TripPlannerChecklistEditorView: View {
    @EnvironmentObject private var currencyPreferenceStore: CurrencyPreferenceStore

    let trip: TripPlannerTrip
    let actorId: UUID?
    let actorName: String
    let countries: [Country]
    let groupVisaNeeds: [TripPlannerTravelerVisaNeed]
    let saveAction: TripPlannerTripSaveAction
    private let countryCurrencyCodesByID: [String: String]
    private let tripLocalCurrencyCodes: [String]

    @State private var overallItems: [TripPlannerChecklistItem]
    @State private var dayPlans: [TripPlannerDayPlan]
    @State private var selectedMonthPage: Date
    @State private var selectedDayPlanID: UUID?
    @State private var isShowingPackingList = false
    @State private var packingProgressEntries: [TripPlannerPackingProgress]
    @State private var packingDraft = TripPlannerPackingDraft(
        item: TripPlannerChecklistTemplates.defaultPackingItem(),
        progressEntries: []
    )
    @State private var packingCommitAction: TripPlannerPackingCommitAction?
    @State private var lastSavedSnapshot: TripPlannerChecklistDraftSnapshot
    @State private var saveFeedbackNonce = 0
    @State private var showSaveSuccess = false

    init(
        trip: TripPlannerTrip,
        actorId: UUID?,
        actorName: String,
        countries: [Country],
        groupVisaNeeds: [TripPlannerTravelerVisaNeed],
        saveAction: TripPlannerTripSaveAction
    ) {
        self.trip = trip
        self.actorId = actorId
        self.actorName = actorName
        self.countries = countries
        self.groupVisaNeeds = groupVisaNeeds
        self.saveAction = saveAction
        let currencyContext = TripPlannerCountryCurrencyContext.make(
            countryIds: trip.countryIds,
            preferredCountries: countries
        )
        self.countryCurrencyCodesByID = currencyContext.codesByCountryID
        self.tripLocalCurrencyCodes = currencyContext.localCurrencyCodes
        _overallItems = State(initialValue: TripPlannerChecklistBuilder.syncedOverallChecklistItems(
            existingItems: trip.overallChecklistItems,
            countries: countries,
            groupVisaNeeds: groupVisaNeeds
        ))
        _packingProgressEntries = State(initialValue: trip.packingProgressEntries)
        let initialPlans = Self.sanitizedChecklistItemIDs(
            in: TripPlannerDayPlanBuilder.syncedDayPlans(
            existingPlans: trip.dayPlans,
            startDate: trip.startDate,
            endDate: trip.endDate,
            countries: zip(trip.countryIds, trip.countryNames).map { ($0, $1) }
            )
        )
        _dayPlans = State(initialValue: initialPlans)
        let initialOverallItems = TripPlannerChecklistBuilder.syncedOverallChecklistItems(
            existingItems: trip.overallChecklistItems,
            countries: countries,
            groupVisaNeeds: groupVisaNeeds
        )
        let initialSharedPackingEntries = TripPlannerPackingCodec.decodeEntries(
            from: initialOverallItems.first(where: { $0.category == .packing })?.notes ?? ""
        )
        let initialSelectedDate = initialPlans.first?.date
            ?? trip.startDate
            ?? Date()
        _selectedMonthPage = State(
            initialValue: TripPlannerAvailabilityCalculator.startOfMonth(for: initialSelectedDate)
        )
        _selectedDayPlanID = State(initialValue: initialPlans.first?.id)
        _lastSavedSnapshot = State(
            initialValue: TripPlannerChecklistDraftSnapshot(
                overallItems: initialOverallItems,
                dayPlans: initialPlans.map { plan in
                    TripPlannerDayPlan(
                        id: plan.id,
                        date: plan.date,
                        kind: plan.kind,
                        countryId: plan.countryId,
                        countryName: plan.countryName,
                        checklistItems: TripPlannerDayPlanBuilder.syncedChecklistItems(plan.checklistItems, dayKind: plan.kind)
                    )
                },
                packingProgressEntries: TripPlannerPackingCodec.sanitizedProgressEntries(
                    trip.packingProgressEntries,
                    sharedEntries: initialSharedPackingEntries
                )
            )
        )
    }

    private var countryOptions: [(id: String, name: String)] {
        zip(trip.countryIds, trip.countryNames).map { ($0, $1) }
    }

    private var monthsToDisplay: [Date] {
        let planDates = dayPlans.map(\.date)
        guard let minDate = planDates.min(), let maxDate = planDates.max() else { return [] }

        let calendar = Calendar.current
        let startMonth = TripPlannerAvailabilityCalculator.startOfMonth(for: minDate)
        let endMonth = TripPlannerAvailabilityCalculator.startOfMonth(for: maxDate)

        var months: [Date] = []
        var current = startMonth

        while current <= endMonth {
            months.append(current)
            guard let next = calendar.date(byAdding: .month, value: 1, to: current) else { break }
            current = next
        }

        return months
    }

    private var selectedDayIndex: Int? {
        if let selectedDayPlanID,
           let selectedIndex = dayPlans.firstIndex(where: { $0.id == selectedDayPlanID }) {
            return selectedIndex
        }

        return dayPlans.indices.first
    }

    private var visaItems: [TripPlannerChecklistItem] {
        overallItems.filter { $0.category == .visa }
    }

    private var packingItemIndex: Int? {
        overallItems.firstIndex { $0.category == .packing }
    }

    private var rideAppGuides: [TripPlannerCountryRideAppGuide] {
        TripPlannerRideAppGuideStore.guides(
            countryIds: trip.countryIds,
            countryNames: trip.countryNames
        )
    }

    private var rideAppSummary: String {
        let appNames = Array(Set(rideAppGuides.flatMap { $0.apps.map(\.name) })).sorted()
        guard !appNames.isEmpty else { return String(localized: "trip_planner.apps_to_download.summary_empty") }

        let visibleNames = appNames.prefix(3).joined(separator: ", ")
        let remainingCount = appNames.count - min(appNames.count, 3)
        if remainingCount > 0 {
            return "\(visibleNames) + \(remainingCount) more"
        }
        return visibleNames
    }

    private var currentDraftSnapshot: TripPlannerChecklistDraftSnapshot {
        let syncedOverallItems = TripPlannerChecklistBuilder.syncedOverallChecklistItems(
            existingItems: overallItems,
            countries: countries,
            groupVisaNeeds: groupVisaNeeds
        )
        let sharedPackingEntries = TripPlannerPackingCodec.decodeEntries(
            from: syncedOverallItems.first(where: { $0.category == .packing })?.notes ?? ""
        )

        return TripPlannerChecklistDraftSnapshot(
            overallItems: syncedOverallItems,
            dayPlans: Self.sanitizedChecklistItemIDs(in: dayPlans.map { plan in
                TripPlannerDayPlan(
                    id: plan.id,
                    date: plan.date,
                    kind: plan.kind,
                    countryId: plan.countryId,
                    countryName: plan.countryName,
                    checklistItems: TripPlannerDayPlanBuilder.syncedChecklistItems(plan.checklistItems, dayKind: plan.kind)
                )
            }),
            packingProgressEntries: TripPlannerPackingCodec.sanitizedProgressEntries(
                packingProgressEntries,
                sharedEntries: sharedPackingEntries
            )
        )
    }

    private var hasUnsavedChanges: Bool {
        currentDraftSnapshot != lastSavedSnapshot
    }

    private var plannerCurrencyCode: String {
        currencyPreferenceStore.reportingCurrency(for: trip.id, fallback: trip.effectivePlannerCurrencyCode)
    }

    private var tripLocalCurrencyCode: String? {
        tripLocalCurrencyCodes.first
    }

    private var displayedMonthPage: Date? {
        if monthsToDisplay.contains(selectedMonthPage) {
            return selectedMonthPage
        }

        return monthsToDisplay.first
    }

    private var displayedMonthIndex: Int? {
        guard let displayedMonthPage else { return nil }
        return monthsToDisplay.firstIndex(of: displayedMonthPage)
    }

    var body: some View {
        ZStack {
            Theme.pageBackground("travel2")
                .ignoresSafeArea()

            VStack(spacing: 0) {
                Theme.titleBanner(String(localized: "trip_planner.checklist.title"))

                ScrollView {
                    VStack(spacing: 18) {
                        TripPlannerSectionCard(
                            title: String(localized: "trip_planner.checklist.overall_trip"),
                            subtitle: ""
                        ) {
                            VStack(alignment: .leading, spacing: 12) {
                                NavigationLink {
                                    TripPlannerVisaChecklistView(
                                        overallItems: $overallItems,
                                        currencyCode: plannerCurrencyCode,
                                        localCurrencyCodes: tripLocalCurrencyCodes,
                                        actorId: actorId,
                                        actorName: actorName
                                    )
                                } label: {
                                    TripPlannerNavigationSectionCard(
                                        title: String(localized: "trip_planner.checklist.visas"),
                                        subtitle: visaItems.isEmpty
                                            ? String(localized: "trip_planner.checklist.no_visa_prep_now")
                                            : String(
                                                format: String(localized: "trip_planner.checklist.visa_items_format"),
                                                locale: AppDisplayLocale.current,
                                                visaItems.count,
                                                visaItems.count == 1 ? "" : "s"
                                            )
                                    ) {
                                        EmptyView()
                                    }
                                }
                                .buttonStyle(.plain)

                                NavigationLink {
                                    TripPlannerAppsToDownloadView(guides: rideAppGuides)
                                } label: {
                                    TripPlannerNavigationSectionCard(
                                        title: String(localized: "trip_planner.apps_to_download.title"),
                                        subtitle: rideAppSummary
                                    ) {
                                        EmptyView()
                                    }
                                }
                                .buttonStyle(.plain)

                                if packingItemIndex != nil {
                                    Button {
                                        openPackingList()
                                    } label: {
                                        TripPlannerNavigationSectionCard(
                                            title: String(localized: "trip_planner.checklist.what_to_pack"),
                                            subtitle: String(localized: "trip_planner.checklist.packing_subtitle")
                                        ) {
                                            EmptyView()
                                        }
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        TripPlannerSectionCard(
                            title: String(localized: "trip_planner.checklist.daily_plans"),
                            subtitle: String(localized: "trip_planner.checklist.daily_plans_subtitle")
                        ) {
                            VStack(alignment: .leading, spacing: 14) {
                                if !monthsToDisplay.isEmpty {
                                    VStack(alignment: .leading, spacing: 8) {
                                        Text("trip_planner.checklist.select_day")
                                            .font(.system(size: 13, weight: .bold))
                                            .foregroundStyle(.black.opacity(0.72))

                                        if let displayedMonthPage,
                                           let displayedMonthIndex {
                                            VStack(alignment: .leading, spacing: 12) {
                                                if monthsToDisplay.count > 1 {
                                                    HStack(spacing: 12) {
                                                        monthNavigationButton(
                                                            systemImage: "chevron.left",
                                                            isEnabled: displayedMonthIndex > 0
                                                        ) {
                                                            selectedMonthPage = monthsToDisplay[displayedMonthIndex - 1]
                                                        }

                                                        Spacer(minLength: 0)

                                                        Text(TripPlannerAvailabilityCalculator.monthTitle(for: displayedMonthPage))
                                                            .font(.system(size: 16, weight: .bold))
                                                            .foregroundStyle(.black)
                                                            .multilineTextAlignment(.center)

                                                        Spacer(minLength: 0)

                                                        monthNavigationButton(
                                                            systemImage: "chevron.right",
                                                            isEnabled: displayedMonthIndex < monthsToDisplay.count - 1
                                                        ) {
                                                            selectedMonthPage = monthsToDisplay[displayedMonthIndex + 1]
                                                        }
                                                    }
                                                }

                                                TripPlannerChecklistMonthCard(
                                                    month: displayedMonthPage,
                                                    plans: dayPlans,
                                                    selectedDayPlanID: $selectedDayPlanID,
                                                    showsMonthTitle: monthsToDisplay.count == 1
                                                )
                                            }
                                        }
                                    }
                                }

                                if let selectedDayIndex {
                                    let plan = dayPlans[selectedDayIndex]

                                    VStack(alignment: .leading, spacing: 12) {
                                        Text(AppDateFormatting.dateString(from: plan.date, dateStyle: .full))
                                            .font(.system(size: 18, weight: .bold))
                                            .foregroundStyle(.black)

                                        TripPlannerDayPlanEditorRow(
                                            plan: bindingForDayPlan(at: selectedDayIndex),
                                            countryOptions: countryOptions,
                                            previousPlan: previousPlan(for: selectedDayIndex),
                                            nextPlan: nextPlan(for: selectedDayIndex)
                                        )

                                        VStack(spacing: 10) {
                                            ForEach(Array(plan.checklistItems.enumerated()), id: \.element.id) { itemIndex, _ in
                                                TripPlannerChecklistItemEditorRow(
                                                    item: bindingForDayItem(dayIndex: selectedDayIndex, itemIndex: itemIndex),
                                                    planDate: plan.date,
                                                    currencyCode: plannerCurrencyCode,
                                                    localCurrencyCodes: localCurrencyCodes(for: plan, at: selectedDayIndex),
                                                    saveFeedbackNonce: saveFeedbackNonce,
                                                    actorId: actorId,
                                                    actorName: actorName,
                                                    showsRemove: true,
                                                    moveOptions: moveOptions(for: selectedDayIndex, item: plan.checklistItems[itemIndex]),
                                                    onMove: { destinationDayPlanID in
                                                        moveDayItem(
                                                            at: itemIndex,
                                                            from: selectedDayIndex,
                                                            to: destinationDayPlanID
                                                        )
                                                    },
                                                    onRemove: {
                                                        removeDayItem(at: itemIndex, from: selectedDayIndex)
                                                    }
                                                )
                                            }
                                        }

                                        let dayExpenses = expenses(for: plan.date)
                                        if !dayExpenses.isEmpty {
                                            VStack(alignment: .leading, spacing: 10) {
                                                Label(String(localized: "trip_planner.expenses.title"), systemImage: "creditcard.fill")
                                                    .font(.system(size: 13, weight: .bold))
                                                    .foregroundStyle(.black.opacity(0.68))

                                                ForEach(dayExpenses) { expense in
                                                    TripPlannerExpenseRow(
                                                        expense: expense,
                                                        participants: expenseParticipants,
                                                        currencyCode: plannerCurrencyCode,
                                                        onEdit: nil
                                                    )
                                                }
                                            }
                                        }

                                        if let accommodationSuggestion = accommodationCarryForwardSuggestion(for: selectedDayIndex) {
                                            Button {
                                                applyAccommodationSuggestion(accommodationSuggestion, to: selectedDayIndex)
                                            } label: {
                                                HStack(alignment: .center, spacing: 10) {
                                                    Image(systemName: "arrow.turn.down.right")
                                                        .font(.system(size: 14, weight: .bold))
                                                        .foregroundStyle(.black.opacity(0.7))

                                                    VStack(alignment: .leading, spacing: 4) {
                                                        Text("trip_planner.checklist.use_last_accommodation")
                                                            .font(.system(size: 14, weight: .bold))
                                                            .foregroundStyle(.black)
                                                        Text(accommodationSuggestion.notes)
                                                            .font(.system(size: 12))
                                                            .foregroundStyle(.black.opacity(0.66))
                                                            .lineLimit(2)
                                                        if let completedByName = accommodationSuggestion.completedByName,
                                                           accommodationSuggestion.isCompleted {
                                                            Text(String(format: String(localized: "trip_planner.checklist.completed_by_format"), locale: AppDisplayLocale.current, completedByName))
                                                                .font(.system(size: 12, weight: .medium))
                                                                .foregroundStyle(.black.opacity(0.55))
                                                        }
                                                    }

                                                    Spacer()

                                                    Text("trip_planner.checklist.apply")
                                                        .font(.system(size: 13, weight: .bold))
                                                        .foregroundStyle(.black)
                                                }
                                                .padding(14)
                                                .background(
                                                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                                                        .fill(Color.white.opacity(0.78))
                                                )
                                            }
                                            .buttonStyle(.plain)
                                        }

                                        checklistSuggestionButtons(
                                            items: availableDaySuggestions(for: plan),
                                            addAction: { addDaySuggestion($0, to: selectedDayIndex) }
                                        )
                                    }
                                } else {
                                    VStack(spacing: 10) {
                                        TripPlannerInfoCard(
                                            text: String(localized: "trip_planner.checklist.add_dates_for_daily"),
                                            systemImage: "calendar.badge.plus"
                                        )
                                    }
                                }
                            }
                        }

                    }
                    .padding(.horizontal, Theme.pageHorizontalInset)
                    .padding(.top, 18)
                    .padding(.bottom, 32)
                }
                .scrollIndicators(.hidden)
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .tripPlannerNavigationChrome {
            Button(String(localized: "common.save")) {
                persistChecklist()
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(
                Capsule()
                    .fill(hasUnsavedChanges ? Theme.accent : Color.gray.opacity(0.55))
            )
            .buttonStyle(.plain)
            .disabled(!hasUnsavedChanges)
            .opacity(hasUnsavedChanges ? 1 : 0.5)
        }
        .overlay(alignment: .top) {
            if showSaveSuccess {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("trip_planner.checklist.saved")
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
        .onAppear {
            logCurrencyContext("appear")
            guard selectedDayPlanID == nil else { return }
            selectedDayPlanID = dayPlans.first?.id
        }
        .onChange(of: monthsToDisplay) { _, months in
            guard let firstMonth = months.first else { return }
            if !months.contains(selectedMonthPage) {
                selectedMonthPage = firstMonth
            }
        }
        .onChange(of: dayPlans.map(\.id)) { _, ids in
            guard !ids.isEmpty else {
                selectedDayPlanID = nil
                return
            }

            if let selectedDayPlanID, ids.contains(selectedDayPlanID) {
                return
            }

            selectedDayPlanID = ids.first
        }
        .navigationDestination(isPresented: $isShowingPackingList) {
            if let packingCommitAction {
                TripPlannerPackingListView(
                    item: packingDraft.item,
                    progressEntries: packingDraft.progressEntries,
                    currencyCode: plannerCurrencyCode,
                    localCurrencyCodes: tripLocalCurrencyCodes,
                    actorId: actorId,
                    actorName: actorName,
                    commitAction: packingCommitAction
                )
            }
        }
    }

    @ViewBuilder
    private func monthNavigationButton(
        systemImage: String,
        isEnabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(.black.opacity(isEnabled ? 0.82 : 0.28))
                .frame(width: 36, height: 36)
                .background(
                    Circle()
                        .fill(Color.white.opacity(isEnabled ? 0.84 : 0.45))
                )
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
    }

    private func availableDaySuggestions(for plan: TripPlannerDayPlan) -> [TripPlannerChecklistItem] {
        let existingKeys = Set(plan.checklistItems.map { suggestionKey(for: $0) })
        return TripPlannerChecklistTemplates.daySuggestions.filter { !existingKeys.contains(suggestionKey(for: $0)) }
    }

    private func localCurrencyCodes(for plan: TripPlannerDayPlan, at dayIndex: Int? = nil) -> [String] {
        let result: [String]
        if plan.kind == .travel {
            var codes: [String] = []

            if let dayIndex,
               let previousCurrencyCode = countryCurrencyCode(for: previousPlan(for: dayIndex)) {
                codes.append(previousCurrencyCode)
            }

            if let dayIndex,
               let nextCurrencyCode = countryCurrencyCode(for: nextPlan(for: dayIndex)) {
                codes.append(nextCurrencyCode)
            }

            result = uniqueCurrencyCodes(codes.isEmpty ? tripLocalCurrencyCodes : codes)
        } else if let currencyCode = countryCurrencyCode(for: plan) {
            result = [currencyCode]
        } else {
            result = tripLocalCurrencyCodes
        }

        return result
    }

    private func countryCurrencyCode(for plan: TripPlannerDayPlan?) -> String? {
        guard let countryId = plan?.countryId?.uppercased() else { return nil }
        return countryCurrencyCodesByID[countryId]
    }

    private func uniqueCurrencyCodes(_ codes: [String]) -> [String] {
        var seen = Set<String>()
        return codes.compactMap { rawCode in
            guard let code = AppCurrencyCatalog.normalizedCode(rawCode),
                  seen.insert(code).inserted
            else {
                return nil
            }
            return code
        }
    }

    private func logCurrencyContext(_ context: String) {
        let mapping = countryCurrencyCodesByID
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: ",")
        TripPlannerDebugLog.probe(
            "TripPlannerChecklistEditor.currency_context",
            "context=\(context) trip=\(TripPlannerDebugLog.tripLabel(trip)) ids=\(trip.countryIds.joined(separator: ",")) countriesProp=\(countries.count) map=\(mapping) locals=\(tripLocalCurrencyCodes.joined(separator: ","))"
        )
    }

    @ViewBuilder
    private func checklistSuggestionButtons(
        items: [TripPlannerChecklistItem],
        addAction: @escaping (TripPlannerChecklistItem) -> Void
    ) -> some View {
        if !items.isEmpty {
            TripPlannerChipGrid(
                items: items.map {
                    TripPlannerChipItem(
                        id: $0.id.uuidString,
                        title: "+ \($0.title)",
                        isSelected: false
                    )
                } + [
                    TripPlannerChipItem(
                        id: "custom",
                        title: "+ \(String(localized: "trip_planner.checklist.category.custom"))",
                        isSelected: false
                    )
                ],
                onTap: { item in
                    if item.id == "custom" {
                        addAction(
                            TripPlannerChecklistItem(
                                category: .custom,
                                title: String(localized: "trip_planner.checklist.custom_task")
                            )
                        )
                    } else if let suggestion = items.first(where: { $0.id.uuidString == item.id }) {
                        addAction(suggestion)
                    }
                }
            )
        } else {
            Button {
                addAction(
                    TripPlannerChecklistItem(
                        category: .custom,
                        title: String(localized: "trip_planner.checklist.custom_task")
                    )
                )
            } label: {
                Label("trip_planner.checklist.add_custom_item", systemImage: "plus")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.white.opacity(0.82))
                    )
            }
            .buttonStyle(.plain)
        }
    }

    private func bindingForVisaItem(at index: Int) -> Binding<TripPlannerChecklistItem> {
        Binding(
            get: { visaItems[index] },
            set: { newValue in
                if let overallIndex = overallItems.firstIndex(where: { $0.id == visaItems[index].id }) {
                    overallItems[overallIndex] = newValue
                }
            }
        )
    }

    private func openPackingList() {
        guard let packingItemIndex else { return }
        packingDraft = TripPlannerPackingDraft(
            item: overallItems[packingItemIndex],
            progressEntries: packingProgressEntries
        )
        packingCommitAction = TripPlannerPackingCommitAction(handler: commitPackingDraft)
        isShowingPackingList = true
    }

    private func commitPackingDraft(_ draft: TripPlannerPackingDraft) {
        let normalized = TripPlannerChecklistTemplates.defaultPackingItem(existing: draft.item)
        guard let packingItemIndex else { return }
        overallItems[packingItemIndex] = normalized
        let sharedEntries = TripPlannerPackingCodec.decodeEntries(from: normalized.notes)
        packingProgressEntries = TripPlannerPackingCodec.sanitizedProgressEntries(
            draft.progressEntries,
            sharedEntries: sharedEntries
        )
    }

    private func bindingForDayPlan(at index: Int) -> Binding<TripPlannerDayPlan> {
        Binding(
            get: { dayPlans[index] },
            set: { newValue in
                let previousValue = dayPlans[index]
                dayPlans[index] = newValue
                cascadeInheritedCountryChanges(from: index, previousValue: previousValue, newValue: newValue)
            }
        )
    }

    private func bindingForDayItem(dayIndex: Int, itemIndex: Int) -> Binding<TripPlannerChecklistItem> {
        Binding(
            get: { dayPlans[dayIndex].checklistItems[itemIndex] },
            set: { newValue in
                var updatedItems = dayPlans[dayIndex].checklistItems
                updatedItems[itemIndex] = newValue
                dayPlans[dayIndex] = TripPlannerDayPlan(
                    id: dayPlans[dayIndex].id,
                    date: dayPlans[dayIndex].date,
                    kind: dayPlans[dayIndex].kind,
                    countryId: dayPlans[dayIndex].countryId,
                    countryName: dayPlans[dayIndex].countryName,
                    checklistItems: updatedItems
                )

                synchronizeLinkedAccommodationItems(using: newValue)
            }
        )
    }

    private func previousPlan(for dayIndex: Int) -> TripPlannerDayPlan? {
        guard dayIndex > 0 else { return nil }
        return dayPlans[dayIndex - 1]
    }

    private func nextPlan(for dayIndex: Int) -> TripPlannerDayPlan? {
        guard dayIndex < dayPlans.count - 1 else { return nil }
        return dayPlans[dayIndex + 1]
    }

    private func expenses(for date: Date) -> [TripPlannerExpense] {
        let calendar = Calendar.current
        let planForDate = dayPlans.first { calendar.isDate($0.date, inSameDayAs: date) }
        let visibleChecklistItems = planForDate?.checklistItems.filter(\.supportsExpenseTracking) ?? []
        let visibleChecklistExpenseKeys = Set(visibleChecklistItems.map(\.expenseSyncKey))

        return TripPlannerExpensesEditorView.sortedExpenses(
            trip.expenses.filter { expense in
                guard calendar.isDate(expense.date, inSameDayAs: date) else { return false }

                if let linkedChecklistItemId = expense.linkedChecklistItemId,
                   visibleChecklistExpenseKeys.contains(linkedChecklistItemId) {
                    return false
                }

                return !visibleChecklistItems.contains { item in
                    expense.matchesChecklistItem(item, date: date, amount: item.linkedExpenseAmount)
                }
            }
        )
    }

    private var expenseParticipants: [TripPlannerExpenseParticipant] {
        var travelers: [TripPlannerFriendSnapshot] = []

        if let actorId {
            travelers.append(
                TripPlannerFriendSnapshot(
                    id: actorId,
                    displayName: actorName,
                    username: "",
                    avatarURL: nil
                )
            )
        }

        if let ownerSnapshot = trip.effectiveOwnerSnapshot {
            travelers.append(ownerSnapshot)
        }

        travelers.append(contentsOf: trip.friends)

        var seen = Set<UUID>()
        return travelers.compactMap { traveler in
            guard seen.insert(traveler.id).inserted else { return nil }
            return TripPlannerExpenseParticipant(friend: traveler)
        }
    }

    private func moveOptions(
        for sourceDayIndex: Int,
        item: TripPlannerChecklistItem
    ) -> [(id: UUID, title: String)] {
        guard item.category == .transportBooking else { return [] }

        return dayPlans.enumerated().compactMap { index, plan in
            guard index != sourceDayIndex else { return nil }
            let dateText = AppDateFormatting.dateString(from: plan.date, template: "EEE MMM d")
            let suffix: String
            if plan.kind == .travel {
                suffix = String(localized: "trip_planner.itinerary.travel_day")
            } else {
                suffix = plan.countryName ?? String(localized: "trip_planner.itinerary.country_day")
            }
            return (id: plan.id, title: "\(dateText) - \(suffix)")
        }
    }

    private func moveDayItem(
        at itemIndex: Int,
        from sourceDayIndex: Int,
        to destinationDayPlanID: UUID
    ) {
        guard dayPlans.indices.contains(sourceDayIndex),
              dayPlans[sourceDayIndex].checklistItems.indices.contains(itemIndex),
              let destinationDayIndex = dayPlans.firstIndex(where: { $0.id == destinationDayPlanID }),
              destinationDayIndex != sourceDayIndex else {
            return
        }

        let sourcePlan = dayPlans[sourceDayIndex]
        let destinationPlan = dayPlans[destinationDayIndex]
        var sourceItems = sourcePlan.checklistItems
        var destinationItems = destinationPlan.checklistItems
        let item = sourceItems.remove(at: itemIndex)
        let movedItem = item.hasLinkedExpenseDetails
            ? item.updatedExpenseLink(
                expenseId: item.linkedExpenseId,
                amount: item.linkedExpenseAmount,
                currencyCode: item.linkedExpenseCurrencyCode,
                date: destinationPlan.date
            )
            : item

        destinationItems.append(movedItem)
        dayPlans[sourceDayIndex] = TripPlannerDayPlan(
            id: sourcePlan.id,
            date: sourcePlan.date,
            kind: sourcePlan.kind,
            countryId: sourcePlan.countryId,
            countryName: sourcePlan.countryName,
            checklistItems: sourceItems
        )
        dayPlans[destinationDayIndex] = TripPlannerDayPlan(
            id: destinationPlan.id,
            date: destinationPlan.date,
            kind: destinationPlan.kind,
            countryId: destinationPlan.countryId,
            countryName: destinationPlan.countryName,
            checklistItems: destinationItems
        )
        selectedDayPlanID = destinationPlan.id
    }

    private func cascadeInheritedCountryChanges(
        from dayIndex: Int,
        previousValue: TripPlannerDayPlan,
        newValue: TripPlannerDayPlan
    ) {
        guard previousValue.kind == .country, newValue.kind == .country else { return }
        guard previousValue.countryId != newValue.countryId else { return }

        let previousCountryId = previousValue.countryId
        let previousCountryName = previousValue.countryName

        for followingIndex in dayPlans.indices where followingIndex > dayIndex {
            let followingPlan = dayPlans[followingIndex]

            if followingPlan.kind == .travel {
                break
            }

            guard followingPlan.kind == .country else { continue }

            let shouldInherit =
                followingPlan.countryId == nil ||
                (previousCountryId != nil && followingPlan.countryId == previousCountryId) ||
                (followingPlan.countryId == nil && followingPlan.countryName == nil) ||
                (previousCountryName != nil && followingPlan.countryName == previousCountryName)

            guard shouldInherit else { break }

            dayPlans[followingIndex] = TripPlannerDayPlan(
                id: followingPlan.id,
                date: followingPlan.date,
                kind: .country,
                countryId: newValue.countryId,
                countryName: newValue.countryName,
                checklistItems: followingPlan.checklistItems
            )
        }
    }

    private func synchronizeLinkedAccommodationItems(using updatedItem: TripPlannerChecklistItem) {
        guard updatedItem.category == .accommodation else { return }

        let syncKey = updatedItem.expenseSyncKey

        for dayIndex in dayPlans.indices {
            var didUpdateDay = false
            var updatedItems = dayPlans[dayIndex].checklistItems

            for itemIndex in updatedItems.indices {
                let existingItem = updatedItems[itemIndex]
                guard existingItem.category == .accommodation else { continue }
                guard existingItem.expenseSyncKey == syncKey else { continue }

                let targetSourceItemId: UUID? = existingItem.id == syncKey ? nil : syncKey
                let synchronizedItem = TripPlannerChecklistItem(
                    id: existingItem.id,
                    category: existingItem.category,
                    title: updatedItem.title,
                    notes: updatedItem.notes,
                    expenseSourceItemId: targetSourceItemId,
                    linkedExpenseId: updatedItem.linkedExpenseId,
                    linkedExpenseAmount: updatedItem.linkedExpenseAmount,
                    linkedExpenseCurrencyCode: updatedItem.linkedExpenseCurrencyCode,
                    linkedExpenseReceipt: updatedItem.linkedExpenseReceipt,
                    linkedExpenseDate: updatedItem.linkedExpenseDate,
                    isCompleted: updatedItem.isCompleted,
                    completedById: updatedItem.completedById,
                    completedByName: updatedItem.completedByName,
                    completedAt: updatedItem.completedAt
                )

                if synchronizedItem != existingItem {
                    updatedItems[itemIndex] = synchronizedItem
                    didUpdateDay = true
                }
            }

            if didUpdateDay {
                dayPlans[dayIndex] = TripPlannerDayPlan(
                    id: dayPlans[dayIndex].id,
                    date: dayPlans[dayIndex].date,
                    kind: dayPlans[dayIndex].kind,
                    countryId: dayPlans[dayIndex].countryId,
                    countryName: dayPlans[dayIndex].countryName,
                    checklistItems: updatedItems
                )
            }
        }
    }

    private func accommodationCarryForwardSuggestion(for dayIndex: Int) -> TripPlannerChecklistItem? {
        guard dayIndex > 0 else { return nil }

        let currentPlan = dayPlans[dayIndex]
        guard currentPlan.kind == .country else { return nil }

        let currentItems = dayPlans[dayIndex].checklistItems
        let currentAccommodation = currentItems.first { $0.category == .accommodation }
        let currentNotes = currentAccommodation?.notes.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard currentNotes.isEmpty else { return nil }

        var searchIndex = dayIndex - 1

        while searchIndex >= 0 {
            let priorPlan = dayPlans[searchIndex]

            if priorPlan.kind == .country, priorPlan.countryId != currentPlan.countryId {
                return nil
            }

            if let priorAccommodation = priorPlan.checklistItems.first(where: {
                $0.category == .accommodation && !$0.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }) {
                return priorAccommodation
            }

            searchIndex -= 1
        }

        return nil
    }

    private func applyAccommodationSuggestion(_ suggestion: TripPlannerChecklistItem, to dayIndex: Int) {
        var updatedItems = dayPlans[dayIndex].checklistItems
        let sharedExpenseSourceId = suggestion.expenseSourceItemId ?? suggestion.id

        if let existingIndex = updatedItems.firstIndex(where: { $0.category == .accommodation }) {
            let existing = updatedItems[existingIndex]
            updatedItems[existingIndex] = TripPlannerChecklistItem(
                id: existing.id,
                category: existing.category,
                title: suggestion.title,
                notes: suggestion.notes,
                expenseSourceItemId: sharedExpenseSourceId,
                linkedExpenseId: suggestion.linkedExpenseId,
                linkedExpenseAmount: suggestion.linkedExpenseAmount,
                linkedExpenseCurrencyCode: suggestion.linkedExpenseCurrencyCode,
                linkedExpenseReceipt: suggestion.linkedExpenseReceipt,
                linkedExpenseDate: suggestion.linkedExpenseDate,
                isCompleted: existing.isCompleted,
                completedById: existing.completedById,
                completedByName: existing.completedByName,
                completedAt: existing.completedAt
            )
        } else {
            updatedItems.insert(
                TripPlannerChecklistItem(
                    category: .accommodation,
                    title: suggestion.title,
                    notes: suggestion.notes,
                    expenseSourceItemId: sharedExpenseSourceId,
                    linkedExpenseId: suggestion.linkedExpenseId,
                    linkedExpenseAmount: suggestion.linkedExpenseAmount,
                    linkedExpenseCurrencyCode: suggestion.linkedExpenseCurrencyCode,
                    linkedExpenseReceipt: suggestion.linkedExpenseReceipt,
                    linkedExpenseDate: suggestion.linkedExpenseDate
                ),
                at: 0
            )
        }

        dayPlans[dayIndex] = TripPlannerDayPlan(
            id: dayPlans[dayIndex].id,
            date: dayPlans[dayIndex].date,
            kind: dayPlans[dayIndex].kind,
            countryId: dayPlans[dayIndex].countryId,
            countryName: dayPlans[dayIndex].countryName,
            checklistItems: updatedItems
        )
        saveFeedbackNonce += 1
    }

    private func addDaySuggestion(_ item: TripPlannerChecklistItem, to dayIndex: Int) {
        var updatedItems = dayPlans[dayIndex].checklistItems
        updatedItems.append(item.duplicatedForNewChecklistEntry())
        dayPlans[dayIndex] = TripPlannerDayPlan(
            id: dayPlans[dayIndex].id,
            date: dayPlans[dayIndex].date,
            kind: dayPlans[dayIndex].kind,
            countryId: dayPlans[dayIndex].countryId,
            countryName: dayPlans[dayIndex].countryName,
            checklistItems: updatedItems
        )
    }

    private func removeDayItem(at itemIndex: Int, from dayIndex: Int) {
        var updatedItems = dayPlans[dayIndex].checklistItems
        updatedItems.remove(at: itemIndex)
        dayPlans[dayIndex] = TripPlannerDayPlan(
            id: dayPlans[dayIndex].id,
            date: dayPlans[dayIndex].date,
            kind: dayPlans[dayIndex].kind,
            countryId: dayPlans[dayIndex].countryId,
            countryName: dayPlans[dayIndex].countryName,
            checklistItems: updatedItems
        )
    }

    private func suggestionKey(for item: TripPlannerChecklistItem) -> String {
        "\(item.category.rawValue)::\(item.title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: AppDisplayLocale.current))"
    }

    private func removeVisaItem(at index: Int) {
        let visaID = visaItems[index].id
        overallItems.removeAll { $0.id == visaID }
    }

    private func canRemoveOverallItem(_ item: TripPlannerChecklistItem) -> Bool {
        item.category != .visa
    }

    private func persistChecklist() {
        let snapshot = currentDraftSnapshot

        saveAction.handler(
            TripPlannerTrip(
                id: trip.id,
                createdAt: trip.createdAt,
                updatedAt: trip.updatedAt,
                title: trip.title,
                notes: trip.notes,
                startDate: trip.startDate,
                endDate: trip.endDate,
                countryIds: trip.countryIds,
                countryNames: trip.countryNames,
                friendIds: trip.friendIds,
                friendNames: trip.friendNames,
                friends: trip.friends,
                ownerId: trip.ownerId,
                ownerSnapshot: trip.effectiveOwnerSnapshot,
                plannerCurrencyCode: trip.plannerCurrencyCode,
                availability: trip.availability,
                dayPlans: snapshot.dayPlans,
                overallChecklistItems: snapshot.overallItems,
                packingProgressEntries: snapshot.packingProgressEntries,
                expenses: trip.expenses
            )
        )

        lastSavedSnapshot = snapshot
        saveFeedbackNonce += 1
        withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) {
            showSaveSuccess = true
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) {
                showSaveSuccess = false
            }
        }
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private static func sanitizedChecklistItemIDs(in plans: [TripPlannerDayPlan]) -> [TripPlannerDayPlan] {
        var seen = Set<UUID>()

        return plans.map { plan in
            var updatedItems: [TripPlannerChecklistItem] = []

            for item in plan.checklistItems {
                if seen.insert(item.id).inserted {
                    updatedItems.append(item)
                } else {
                    updatedItems.append(
                        TripPlannerChecklistItem(
                            category: item.category,
                            title: item.title,
                            notes: item.notes,
                            expenseSourceItemId: item.expenseSourceItemId,
                            linkedExpenseId: item.linkedExpenseId,
                            linkedExpenseAmount: item.linkedExpenseAmount,
                            linkedExpenseCurrencyCode: item.linkedExpenseCurrencyCode,
                            linkedExpenseReceipt: item.linkedExpenseReceipt,
                            linkedExpenseDate: item.linkedExpenseDate,
                            isCompleted: item.isCompleted,
                            completedById: item.completedById,
                            completedByName: item.completedByName,
                            completedAt: item.completedAt
                        )
                    )
                }
            }

            return TripPlannerDayPlan(
                id: plan.id,
                date: plan.date,
                kind: plan.kind,
                countryId: plan.countryId,
                countryName: plan.countryName,
                checklistItems: updatedItems
            )
        }
    }
}

private struct TripPlannerChecklistDraftSnapshot: Equatable {
    let overallItems: [TripPlannerChecklistItem]
    let dayPlans: [TripPlannerDayPlan]
    let packingProgressEntries: [TripPlannerPackingProgress]
}

private struct TripPlannerChecklistMonthCard: View {
    let month: Date
    let plans: [TripPlannerDayPlan]
    @Binding var selectedDayPlanID: UUID?
    var showsMonthTitle = true

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 7)

    private var daySlots: [Date?] {
        TripPlannerAvailabilityCalculator.daySlots(for: month)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if showsMonthTitle {
                Text(TripPlannerAvailabilityCalculator.monthTitle(for: month))
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.black)
            }

            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(TripPlannerAvailabilityCalculator.weekdaySymbols(), id: \.self) { symbol in
                    Text(symbol)
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.black.opacity(0.55))
                        .frame(maxWidth: .infinity)
                }

                ForEach(Array(daySlots.enumerated()), id: \.offset) { _, day in
                    if let day {
                        TripPlannerChecklistDayCell(
                            date: day,
                            month: month,
                            plans: plans,
                            selectedDayPlanID: $selectedDayPlanID
                        )
                    } else {
                        Color.clear
                            .frame(height: 42)
                    }
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white.opacity(0.72))
        )
    }
}

private struct TripPlannerVisaChecklistView: View {
    @Binding var overallItems: [TripPlannerChecklistItem]
    let currencyCode: String
    var localCurrencyCodes: [String] = []
    let actorId: UUID?
    let actorName: String

    private var visaItems: [TripPlannerChecklistItem] {
        overallItems.filter { $0.category == .visa }
    }

    var body: some View {
        ZStack {
            Theme.pageBackground("travel2")
                .ignoresSafeArea()

            VStack(spacing: 0) {
                Theme.titleBanner(String(localized: "trip_planner.visa_checklist.title"))

                ScrollView {
                    VStack(spacing: 18) {
                        TripPlannerSectionCard(
                            title: String(localized: "trip_planner.visa_checklist.requirements_title"),
                            subtitle: String(localized: "trip_planner.visa_checklist.requirements_subtitle")
                        ) {
                            if visaItems.isEmpty {
                                TripPlannerInfoCard(
                                    text: String(localized: "trip_planner.visa_checklist.empty"),
                                    systemImage: "globe"
                                )
                            } else {
                                VStack(spacing: 10) {
                                    ForEach(visaItems.indices, id: \.self) { index in
                                        TripPlannerChecklistItemEditorRow(
                                            item: visaBinding(at: index),
                                            planDate: Date(),
                                            currencyCode: currencyCode,
                                            localCurrencyCodes: localCurrencyCodes,
                                            saveFeedbackNonce: 0,
                                            actorId: actorId,
                                            actorName: actorName,
                                            showsRemove: false,
                                            onRemove: {}
                                        )
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, Theme.pageHorizontalInset)
                        .padding(.top, 18)
                        .padding(.bottom, 32)
                    }
                }
                .scrollIndicators(.hidden)
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func visaBinding(at index: Int) -> Binding<TripPlannerChecklistItem> {
        Binding(
            get: { visaItems[index] },
            set: { newValue in
                if let overallIndex = overallItems.firstIndex(where: { $0.id == visaItems[index].id }) {
                    overallItems[overallIndex] = newValue
                }
            }
        )
    }
}

private struct TripPlannerPackingListView: View {
    @Environment(\.dismiss) private var dismiss

    @State private var item: TripPlannerChecklistItem
    @State private var progressEntries: [TripPlannerPackingProgress]
    let currencyCode: String
    let localCurrencyCodes: [String]
    let actorId: UUID?
    let actorName: String
    let commitAction: TripPlannerPackingCommitAction

    init(
        item: TripPlannerChecklistItem,
        progressEntries: [TripPlannerPackingProgress],
        currencyCode: String,
        localCurrencyCodes: [String] = [],
        actorId: UUID?,
        actorName: String,
        commitAction: TripPlannerPackingCommitAction
    ) {
        self._item = State(initialValue: item)
        self._progressEntries = State(initialValue: progressEntries)
        self.currencyCode = currencyCode
        self.localCurrencyCodes = localCurrencyCodes
        self.actorId = actorId
        self.actorName = actorName
        self.commitAction = commitAction
    }

    private var sharedEntries: [TripPlannerPackingEntry] {
        TripPlannerPackingCodec.decodeEntries(from: item.notes)
    }

    private var actorKey: String {
        actorId?.uuidString ?? "local-user"
    }

    private var actorDisplayName: String {
        let trimmed = actorName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? String(localized: "trip_planner.packing.actor_fallback") : trimmed
    }

    private var checkedEntryIDs: Set<UUID> {
        Set(progressEntries.first(where: { $0.userKey == actorKey })?.checkedEntryIDs ?? [])
    }

    var body: some View {
        ZStack {
            Theme.pageBackground("travel2")
                .ignoresSafeArea()

            VStack(spacing: 0) {
                Theme.titleBanner(String(localized: "trip_planner.packing.title"))

                ScrollView {
                    VStack(spacing: 18) {
                        TripPlannerSectionCard(
                            title: String(localized: "trip_planner.packing.list_title"),
                            subtitle: String(localized: "trip_planner.packing.list_subtitle")
                        ) {
                            VStack(alignment: .leading, spacing: 12) {
                                TripPlannerInfoCard(
                                    text: String(localized: "trip_planner.packing.liquids_hint"),
                                    systemImage: "suitcase.rolling.fill"
                                )

                                TripPlannerChecklistItemEditorRow(
                                    item: $item,
                                    planDate: Date(),
                                    currencyCode: currencyCode,
                                    localCurrencyCodes: localCurrencyCodes,
                                    saveFeedbackNonce: 0,
                                    actorId: actorId,
                                    actorName: actorName,
                                    showsRemove: false,
                                    showsCompletion: false,
                                    showsTitleField: false,
                                    showsCategoryLabel: false,
                                    onRemove: {}
                                )
                            }
                        }
                        
                        TripPlannerSectionCard(
                            title: String(localized: "trip_planner.packing.progress_title"),
                            subtitle: String(format: String(localized: "trip_planner.packing.progress_subtitle_format"), locale: AppDisplayLocale.current, actorDisplayName)
                        ) {
                            if sharedEntries.isEmpty {
                                TripPlannerInfoCard(
                                    text: String(localized: "trip_planner.packing.progress_empty"),
                                    systemImage: "checkmark.circle"
                                )
                            } else {
                                VStack(spacing: 10) {
                                    ForEach(sharedEntries) { entry in
                                        TripPlannerPersonalPackingEntryRow(
                                            entry: entry,
                                            isChecked: checkedEntryIDs.contains(entry.id),
                                            onToggle: {
                                                togglePersonalEntry(entry.id)
                                            }
                                        )
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, Theme.pageHorizontalInset)
                    .padding(.top, 18)
                    .padding(.bottom, 32)
                }
                .scrollIndicators(.hidden)
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .tripPlannerNavigationChrome {
            Button(String(localized: "common.save")) {
                commitAndDismiss()
            }
            .foregroundStyle(.black)
            .font(.system(size: 17, weight: .semibold))
        }
        .onDisappear {
            commitAction.handler(sanitizedDraft())
        }
    }

    private func commitAndDismiss() {
        commitAction.handler(sanitizedDraft())
        dismiss()
    }

    private func togglePersonalEntry(_ id: UUID) {
        var updatedIDs = checkedEntryIDs
        if updatedIDs.contains(id) {
            updatedIDs.remove(id)
        } else {
            updatedIDs.insert(id)
        }

        let updatedProgress = TripPlannerPackingProgress(
            userKey: actorKey,
            userName: actorDisplayName,
            checkedEntryIDs: Array(updatedIDs).sorted { $0.uuidString < $1.uuidString }
        )

        if let existingIndex = progressEntries.firstIndex(where: { $0.userKey == actorKey }) {
            progressEntries[existingIndex] = updatedProgress
        } else {
            progressEntries.append(updatedProgress)
        }
    }

    private func sanitizedDraft() -> TripPlannerPackingDraft {
        let normalizedItem = TripPlannerChecklistTemplates.defaultPackingItem(existing: item)
        let normalizedSharedEntries = TripPlannerPackingCodec.decodeEntries(from: normalizedItem.notes)
        return TripPlannerPackingDraft(
            item: normalizedItem,
            progressEntries: TripPlannerPackingCodec.sanitizedProgressEntries(
                progressEntries,
                sharedEntries: normalizedSharedEntries
            )
        )
    }
}

private struct TripPlannerPersonalPackingEntryRow: View {
    let entry: TripPlannerPackingEntry
    let isChecked: Bool
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: isChecked ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(isChecked ? Color(red: 0.14, green: 0.50, blue: 0.25) : .black.opacity(0.42))

                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.black)

                    if !entry.note.isEmpty {
                        Text(entry.note)
                            .font(.system(size: 12))
                            .foregroundStyle(.black.opacity(0.62))
                    }
                }

                Spacer(minLength: 0)
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color.white.opacity(0.78))
            )
        }
        .buttonStyle(.plain)
    }
}

private struct TripPlannerChecklistDayCell: View {
    let date: Date
    let month: Date
    let plans: [TripPlannerDayPlan]
    @Binding var selectedDayPlanID: UUID?

    private var planForDate: TripPlannerDayPlan? {
        let calendar = Calendar.current
        return plans.first { calendar.isDate($0.date, inSameDayAs: date) }
    }

    private var isSelected: Bool {
        guard let planForDate else { return false }
        return planForDate.id == selectedDayPlanID
    }

    private var isInMonth: Bool {
        Calendar.current.isDate(date, equalTo: month, toGranularity: .month)
    }

    private var isCompletedDay: Bool {
        guard let planForDate else { return false }
        let items = planForDate.checklistItems
        guard !items.isEmpty else { return false }
        return items.allSatisfy(\.isCompleted)
    }

    var body: some View {
        Button {
            selectedDayPlanID = planForDate?.id
        } label: {
            VStack(spacing: 4) {
                Text(AppNumberFormatting.integerString(Calendar.current.component(.day, from: date)))
                    .font(.system(size: 13, weight: isSelected ? .bold : .semibold))
                    .foregroundStyle(isSelected || isCompletedDay ? .white : .black)

                if let planForDate {
                    Image(systemName: planForDate.kind == .travel ? "airplane" : "bed.double.fill")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(isSelected || isCompletedDay ? .white.opacity(0.95) : .black.opacity(0.58))
                } else {
                    Circle()
                        .fill(Color.clear)
                        .frame(width: 8, height: 8)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 42)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(backgroundColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(borderColor, lineWidth: isSelected ? 1.4 : 1)
            )
            .opacity(isInMonth ? 1 : 0.35)
        }
        .buttonStyle(.plain)
        .disabled(planForDate == nil)
    }

    private var backgroundColor: Color {
        if isSelected {
            if isCompletedDay {
                return Color(red: 0.17, green: 0.55, blue: 0.28)
            }
            return Color.black.opacity(0.84)
        }
        if isCompletedDay {
            return Color(red: 0.22, green: 0.66, blue: 0.34)
        }
        if planForDate != nil {
            return Color.white.opacity(0.88)
        }
        return Color.white.opacity(0.42)
    }

    private var borderColor: Color {
        if isSelected {
            if isCompletedDay {
                return Color(red: 0.13, green: 0.42, blue: 0.21)
            }
            return Color.black.opacity(0.9)
        }
        if isCompletedDay {
            return Color(red: 0.13, green: 0.42, blue: 0.21).opacity(0.75)
        }
        return Color.black.opacity(planForDate != nil ? 0.08 : 0.03)
    }
}

private struct TripPlannerChecklistItemEditorRow: View {
    @EnvironmentObject private var currencyPreferenceStore: CurrencyPreferenceStore

    @Binding var item: TripPlannerChecklistItem
    let planDate: Date
    let currencyCode: String
    let localCurrencyCodes: [String]
    let saveFeedbackNonce: Int
    let actorId: UUID?
    let actorName: String
    let showsRemove: Bool
    let showsCompletion: Bool
    let showsTitleField: Bool
    let showsCategoryLabel: Bool
    let moveOptions: [(id: UUID, title: String)]
    let onMove: ((UUID) -> Void)?
    let onRemove: () -> Void

    @State private var linkedExpenseAmountText = ""
    @State private var linkedExpenseCurrencyCode = ""

    private var storedChecklistCostText: String {
        if let receipt = item.linkedExpenseReceipt, receipt.currencyCode == linkedExpenseCurrencyCode {
            return AppCurrencyFormatter.editableText(amount: receipt.amount, currencyCode: receipt.currencyCode, locale: .current)
        }
        if let ledger = item.linkedExpenseAmount, item.linkedExpenseCurrencyCode == "USD",
           linkedExpenseCurrencyCode == "USD" {
            return AppCurrencyFormatter.editableText(amount: ledger, currencyCode: "USD", locale: .current)
        }
        return ""
    }

    private func loadChecklistCost() {
        linkedExpenseCurrencyCode = item.linkedExpenseCurrencyCode
            ?? localCurrencyCodes.first ?? currencyPreferenceStore.defaultCurrencyCode
        linkedExpenseAmountText = storedChecklistCostText
    }

    private func updateChecklistCost(_ text: String) {
        linkedExpenseAmountText = text
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            // Selecting a new currency is not permission to erase or relabel a saved expense.
            guard item.linkedExpenseCurrencyCode == linkedExpenseCurrencyCode else { return }
            item = item.updatedExpenseLink(expenseId: item.linkedExpenseId,
                amount: nil, currencyCode: linkedExpenseCurrencyCode, date: nil)
            return
        }
        guard let amount = Double(trimmed.replacingOccurrences(of: Locale.current.decimalSeparator ?? ".", with: ".")),
              amount.isFinite, amount > 0 else { return }
        let code = linkedExpenseCurrencyCode
        let snapshot = currencyPreferenceStore.exchangeRateSnapshot
        let rate: Double
        let source: String
        if let saved = item.linkedExpenseReceipt, saved.currencyCode == code, saved.usdPerUnit.isFinite, saved.usdPerUnit > 0 {
            rate = saved.usdPerUnit
            source = saved.rateSource
        } else if code == "USD" {
            rate = 1
            source = "USD charge (no conversion)"
        } else {
            guard let liveRate = CurrencyConversion.convert(1, from: code, to: "USD", snapshot: snapshot) else { return }
            rate = liveRate
            source = "ExchangeRate-API" + (snapshot.map {
                " • " + AppDateFormatting.dateString(from: $0.publishedAt ?? $0.fetchedAt, dateStyle: .medium)
            } ?? "")
        }
        guard let usd = TripPlannerLockedExpenseRate.convertToUSD(amount: amount, rate: rate) else { return }
        item = item.updatedExpenseLink(expenseId: item.linkedExpenseId, amount: usd, currencyCode: code,
            date: planDate, receipt: TripPlannerChecklistReceipt(currencyCode: code, amount: amount,
                usdPerUnit: rate, rateSource: source))
    }

    private var notePlaceholder: String {
        switch item.category {
        case .accommodation:
            return String(localized: "trip_planner.checklist.note_placeholder.accommodation")
        case .packing:
            return ""
        default:
            return String(localized: "trip_planner.checklist.note_placeholder.default")
        }
    }

    private var titlePlaceholder: String {
        switch item.category {
        case .accommodation:
            return String(localized: "trip_planner.checklist.title_placeholder.accommodation")
        case .attractionTickets:
            return String(localized: "trip_planner.checklist.title_placeholder.attraction_tickets")
        case .transportBooking:
            return String(localized: "trip_planner.checklist.title_placeholder.transport_booking")
        case .reservation:
            return String(localized: "trip_planner.checklist.title_placeholder.reservation")
        case .visa:
            return String(localized: "trip_planner.checklist.title_placeholder.visa")
        case .insurance:
            return String(localized: "trip_planner.checklist.title_placeholder.insurance")
        case .packing:
            return String(localized: "trip_planner.checklist.title_placeholder.packing")
        case .custom:
            return String(localized: "trip_planner.checklist.title_placeholder.custom")
        }
    }

    private var titleBinding: Binding<String> {
        Binding(
            get: {
                let trimmed = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed == titlePlaceholder ? "" : item.title
            },
            set: { newValue in
                item = item.updatedTitle(newValue)
            }
        )
    }

    init(
        item: Binding<TripPlannerChecklistItem>,
        planDate: Date,
        currencyCode: String,
        localCurrencyCodes: [String] = [],
        saveFeedbackNonce: Int,
        actorId: UUID?,
        actorName: String,
        showsRemove: Bool,
        showsCompletion: Bool = true,
        showsTitleField: Bool = true,
        showsCategoryLabel: Bool = true,
        moveOptions: [(id: UUID, title: String)] = [],
        onMove: ((UUID) -> Void)? = nil,
        onRemove: @escaping () -> Void
    ) {
        self._item = item
        self.planDate = planDate
        self.currencyCode = currencyCode
        self.localCurrencyCodes = localCurrencyCodes
        self.saveFeedbackNonce = saveFeedbackNonce
        self.actorId = actorId
        self.actorName = actorName
        self.showsRemove = showsRemove
        self.showsCompletion = showsCompletion
        self.showsTitleField = showsTitleField
        self.showsCategoryLabel = showsCategoryLabel
        self.moveOptions = moveOptions
        self.onMove = onMove
        self.onRemove = onRemove
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                if showsCompletion {
                    Button {
                        item = item.updatedCompletion(
                            isCompleted: !item.isCompleted,
                            actorId: actorId,
                            actorName: actorName
                        )
                    } label: {
                        Image(systemName: item.isCompleted ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 20, weight: .bold))
                            .foregroundStyle(item.isCompleted ? Color(red: 0.14, green: 0.50, blue: 0.25) : .black.opacity(0.42))
                    }
                    .buttonStyle(.plain)
                }

                VStack(alignment: .leading, spacing: 8) {
                    if showsTitleField {
                        TextField(titlePlaceholder, text: titleBinding)
                        .textInputAutocapitalization(.sentences)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.black)

                        if let completedByName = item.completedByName,
                           item.isCompleted,
                           showsCompletion {
                            Text(String(format: String(localized: "trip_planner.checklist.completed_by_format"), locale: AppDisplayLocale.current, completedByName))
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.black.opacity(0.55))
                        }
                    }

                    if item.category == .packing {
                        TripPlannerPackingEntriesEditor(item: $item)
                    } else {
                        TextField(notePlaceholder, text: Binding(
                            get: { item.notes },
                            set: { item = item.updatedNotes($0) }
                        ))
                        .textInputAutocapitalization(.sentences)
                        .font(.system(size: 13))
                        .foregroundStyle(.black.opacity(0.78))

                        if !item.notes.detectedURLs.isEmpty {
                            TripPlannerDetectedLinkList(text: item.notes)
                        }
                    }

                    if item.supportsExpenseTracking {
                        VStack(alignment: .leading, spacing: 10) {
                            if !item.hasLinkedExpenseDetails {
                                Text("trip_planner.checklist.add_cost_hint")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(.black.opacity(0.58))
                            }

                            HStack(alignment: .top, spacing: 10) {
                                TripPlannerCurrencyInput(
                                    title: String(localized: "trip_planner.checklist.cost"),
                                    currencyCode: linkedExpenseCurrencyCode,
                                    currencySelection: $linkedExpenseCurrencyCode,
                                    suggestedCurrencyCodes: [
                                        currencyPreferenceStore.defaultCurrencyCode
                                    ] + localCurrencyCodes.map(Optional.some),
                                    text: Binding(
                                        get: { linkedExpenseAmountText },
                                        set: { updateChecklistCost($0) }
                                    ),
                                    placeholder: "0.00"
                                )
                            }

                            if let oldAmount = item.linkedExpenseAmount,
                               linkedExpenseAmountText.isEmpty {
                                Text("Saved cost: " + AppCurrencyFormatter.string(amount: oldAmount, currencyCode: "USD", minimumFractionDigits: 2)
                                    + (item.linkedExpenseCurrencyCode.map { " • Entered in " + $0 } ?? ""))
                                    .font(.caption)
                                    .foregroundStyle(.black.opacity(0.65))
                                if item.linkedExpenseReceipt == nil && item.linkedExpenseCurrencyCode != "USD" {
                                    Text("Exact receipt not saved. Restore it in Expenses to keep the existing balance.")
                                        .font(.caption2)
                                        .foregroundStyle(.black.opacity(0.65))
                                }
                            }
                            if item.hasLinkedExpenseDetails {
                                Label("trip_planner.checklist.synced_to_expenses", systemImage: "checkmark.circle.fill")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundStyle(.black.opacity(0.75))
                            }
                        }
                    }

                    if showsCategoryLabel {
                        HStack(spacing: 8) {
                            if showsCategoryLabel {
                                Label(item.category.title, systemImage: item.category.symbolName)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.black.opacity(0.6))
                            }
                        }
                    }
                }

                Spacer(minLength: 0)

                if let onMove, !moveOptions.isEmpty {
                    Menu {
                        ForEach(moveOptions, id: \.id) { option in
                            Button {
                                onMove(option.id)
                            } label: {
                                Label(option.title, systemImage: "calendar")
                            }
                        }
                    } label: {
                        Image(systemName: "calendar.badge.clock")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.black.opacity(0.7))
                            .padding(8)
                            .background(Circle().fill(Color.white.opacity(0.8)))
                    }
                    .buttonStyle(.plain)
                }

                if showsRemove {
                    Button(role: .destructive) {
                        onRemove()
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.black.opacity(0.7))
                            .padding(8)
                            .background(Circle().fill(Color.white.opacity(0.8)))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white.opacity(0.78))
        )
        .onAppear { loadChecklistCost() }
        .onChange(of: item.id) { _, _ in loadChecklistCost() }
        .onChange(of: saveFeedbackNonce) { _, _ in loadChecklistCost() }
        .onChange(of: linkedExpenseCurrencyCode) { _, newCode in
            let normalized = AppCurrencyCatalog.normalizedCode(newCode) ?? currencyCode
            if normalized != newCode { linkedExpenseCurrencyCode = normalized }
            linkedExpenseAmountText = storedChecklistCostText
        }
    }
}

private struct TripPlannerPackingEntriesEditor: View {
    @Binding var item: TripPlannerChecklistItem
    @State private var entries: [TripPlannerPackingEntry]
    @State private var customPackingItem = ""
    @State private var customPackingNote = ""

    init(item: Binding<TripPlannerChecklistItem>) {
        self._item = item
        self._entries = State(initialValue: TripPlannerPackingCodec.decodeEntries(from: item.wrappedValue.notes))
    }

    private var availablePackingSuggestions: [String] {
        TripPlannerChecklistTemplates.packingSuggestions.filter { suggestion in
            !entries.contains { $0.title.caseInsensitiveCompare(suggestion) == .orderedSame }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !entries.isEmpty {
                VStack(spacing: 8) {
                    ForEach($entries) { $entry in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Image(systemName: "circle.fill")
                                    .font(.system(size: 6))
                                    .foregroundStyle(.black.opacity(0.42))

                                Text(entry.title)
                                    .font(.system(size: 13))
                                    .foregroundStyle(.black.opacity(0.78))

                                Spacer(minLength: 0)

                                Button {
                                    removePackingItem(id: entry.id)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.black.opacity(0.45))
                                }
                                .buttonStyle(.plain)
                            }

                            TextField(String(localized: "trip_planner.checklist.add_note_optional"), text: $entry.note)
                                .textInputAutocapitalization(.sentences)
                                .font(.system(size: 12))
                                .foregroundStyle(.black.opacity(0.68))
                                .padding(.leading, 14)
                        }
                    }
                }
            }

            if !availablePackingSuggestions.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(availablePackingSuggestions, id: \.self) { suggestion in
                            Button {
                                appendPackingItem(suggestion)
                            } label: {
                                Text("+ \(suggestion)")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 8)
                                    .background(
                                        Capsule()
                                            .fill(Color.white.opacity(0.86))
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                VStack(spacing: 8) {
                    TextField(String(localized: "trip_planner.checklist.add_custom_item"), text: $customPackingItem)
                        .textInputAutocapitalization(.sentences)
                        .font(.system(size: 13))
                        .foregroundStyle(.black.opacity(0.78))

                    TextField(String(localized: "trip_planner.checklist.add_note_optional"), text: $customPackingNote)
                        .textInputAutocapitalization(.sentences)
                        .font(.system(size: 12))
                        .foregroundStyle(.black.opacity(0.68))
                }

                Button {
                    let trimmed = customPackingItem.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    appendPackingItem(trimmed, note: customPackingNote)
                    customPackingItem = ""
                    customPackingNote = ""
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(.black.opacity(0.7))
                }
                .buttonStyle(.plain)
            }
        }
        .onChange(of: entries) { _, newEntries in
            let encoded = TripPlannerPackingCodec.encodeEntries(newEntries)
            if item.notes != encoded {
                item = item.updatedNotes(encoded)
            }
        }
        .onChange(of: item.notes) { _, newValue in
            let encodedEntries = TripPlannerPackingCodec.encodeEntries(entries)
            guard newValue != encodedEntries else { return }
            entries = TripPlannerPackingCodec.decodeEntries(from: newValue)
        }
    }

    private func appendPackingItem(_ value: String, note: String = "") {
        entries.append(
            TripPlannerPackingEntry(
                id: UUID(),
                title: value,
                note: note.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        )
    }

    private func removePackingItem(id: UUID) {
        entries.removeAll { $0.id == id }
    }
}

private struct TripPlannerExpenseParticipant: Identifiable, Hashable {
    let id: String
    let name: String
    let username: String?
    let avatarURL: String?

    var firstName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return username ?? "" }
        return trimmed.split(separator: " ").first.map(String.init) ?? trimmed
    }

    nonisolated init(friend: TripPlannerFriendSnapshot) {
        self.id = friend.id.uuidString
        self.name = friend.displayName
        self.username = friend.username
        self.avatarURL = friend.avatarURL
    }
}

private struct TripPlannerExpenseShareDraftState: Equatable {
    var isPaid: Bool
    var paymentMethod: TripPlannerExpensePaymentMethod?
}

private struct TripPlannerExpenseBalance: Identifiable {
    let participantId: String
    let participantName: String
    let amount: Double

    var id: String { participantId }
    var isOwed: Bool { amount > 0.009 }
    var owes: Bool { amount < -0.009 }
}

private struct TripPlannerExpensesPreviewSection: View {
    @EnvironmentObject private var currencyPreferenceStore: CurrencyPreferenceStore

    let expenses: [TripPlannerExpense]
    let currencyCode: String

    private var totalSpent: Double {
        expenses.reduce(0) { $0 + $1.totalAmount }
    }

    private var outstandingTotal: Double {
        expenses.reduce(0) { total, expense in total + expense.shares.filter { !$0.isPaid && $0.participantId != expense.paidById }.reduce(0) { $0 + $1.amountOwed } }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            TripPlannerStatPill(
                title: String(localized: "trip_planner.expenses.stats.total_logged"),
                detail: AppNumberFormatting.localizedDigits(
                    in: String(
                        format: String(localized: "trip_planner.expenses.stats.expense_count"),
                        locale: AppDisplayLocale.current,
                        expenses.count
                    )
                )
            ) {
                amountValue(totalSpent)
            }

            TripPlannerStatPill(
                title: String(localized: "trip_planner.expenses.stats.still_owed"),
                detail: outstandingTotal > 0 ? String(localized: "trip_planner.expenses.stats.tap_view_balances") : String(localized: "trip_planner.expenses.stats.tap_manage_expenses")
            ) {
                amountValue(outstandingTotal)
            }
        }
    }

    @ViewBuilder
    private func amountValue(_ amount: Double) -> some View {
        AppCurrencyAmountLabel(
            amount: TripPlannerCurrencyDisplay.amountFromUSD(
                amount,
                currencyCode: currencyCode,
                snapshot: currencyPreferenceStore.tripExchangeRateSnapshot
            ),
            currencyCode: currencyCode,
            font: .system(size: 21, weight: .bold),
            fontSize: 21,
            color: .black,
            minimumFractionDigits: 2
        )
    }
}

private struct TripPlannerExpensesSection: View {
    @EnvironmentObject private var currencyPreferenceStore: CurrencyPreferenceStore

    let expenses: [TripPlannerExpense]
    let participants: [TripPlannerFriendSnapshot]
    let currencyCode: String

    private var totalSpent: Double {
        expenses.reduce(0) { $0 + $1.totalAmount }
    }

    private var outstandingTotal: Double {
        expenses.reduce(0) { total, expense in total + expense.shares.filter { !$0.isPaid && $0.participantId != expense.paidById }.reduce(0) { $0 + $1.amountOwed } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                TripPlannerStatPill(
                    title: String(localized: "trip_planner.expenses.stats.total_logged"),
                    detail: String(
                        format: String(localized: "trip_planner.expenses.stats.expense_count"),
                        locale: AppDisplayLocale.current,
                        expenses.count
                    )
                ) {
                    amountValue(totalSpent)
                }

                TripPlannerStatPill(
                    title: String(localized: "trip_planner.expenses.stats.still_owed"),
                    detail: outstandingTotal > 0 ? String(localized: "trip_planner.expenses.stats.unpaid_balances") : String(localized: "trip_planner.expenses.stats.everyone_settled")
                ) {
                    amountValue(outstandingTotal)
                }
            }

            if expenses.isEmpty {
                TripPlannerInfoCard(
                    text: String(localized: "trip_planner.expenses.stats.empty"),
                    systemImage: "creditcard"
                )
            } else {
                VStack(spacing: 10) {
                    ForEach(expenses.prefix(3)) { expense in
                        TripPlannerExpenseRow(
                            expense: expense,
                            participants: participants.map(TripPlannerExpenseParticipant.init(friend:)),
                            currencyCode: currencyCode,
                            onEdit: nil
                        )
                    }

                    if expenses.count > 3 {
                        TripPlannerInfoCard(
                            text: String(
                                format: String(localized: "trip_planner.expenses.stats.more_expenses"),
                                locale: AppDisplayLocale.current,
                                expenses.count - 3
                            ),
                            systemImage: "ellipsis.circle.fill"
                        )
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func amountValue(_ amount: Double) -> some View {
        AppCurrencyAmountLabel(
            amount: TripPlannerCurrencyDisplay.amountFromUSD(
                amount,
                currencyCode: currencyCode,
                snapshot: currencyPreferenceStore.tripExchangeRateSnapshot
            ),
            currencyCode: currencyCode,
            font: .system(size: 21, weight: .bold),
            fontSize: 21,
            color: .black,
            minimumFractionDigits: 2
        )
    }
}

private struct TripPlannerExpensesEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var currencyPreferenceStore: CurrencyPreferenceStore

    let trip: TripPlannerTrip
    let participants: [TripPlannerFriendSnapshot]
    let initialCurrencyCode: String
    private var currencyCode: String {
        currencyPreferenceStore.reportingCurrency(for: trip.id, fallback: initialCurrencyCode)
    }
    let onSave: (TripPlannerTrip) -> Void
    private let countryCurrencyCodesByID: [String: String]
    private let tripLocalCurrencyCodes: [String]

    @State private var expenses: [TripPlannerExpense]
    @State private var composerPresentation: TripPlannerExpenseComposerPresentation?
    @State private var selectedBalance: TripPlannerExpenseBalance?

    init(
        trip: TripPlannerTrip,
        participants: [TripPlannerFriendSnapshot],
        currencyCode: String,
        onSave: @escaping (TripPlannerTrip) -> Void
    ) {
        self.trip = trip
        self.participants = participants
        self.initialCurrencyCode = currencyCode
        self.onSave = onSave
        let currencyContext = TripPlannerCountryCurrencyContext.make(countryIds: trip.countryIds)
        self.countryCurrencyCodesByID = currencyContext.codesByCountryID
        self.tripLocalCurrencyCodes = currencyContext.localCurrencyCodes
        _expenses = State(initialValue: Self.sortedExpenses(trip.expenses))
    }

    private var expenseParticipants: [TripPlannerExpenseParticipant] {
        participants.map(TripPlannerExpenseParticipant.init(friend:))
    }

    private var balances: [TripPlannerExpenseBalance] {
        var totals = Dictionary(uniqueKeysWithValues: expenseParticipants.map { ($0.id, 0.0) })

        for expense in expenses {
            for share in expense.shares where !share.isPaid && share.participantId != expense.paidById {
                totals[expense.paidById, default: 0] += share.amountOwed
                totals[share.participantId, default: 0] -= share.amountOwed
            }
        }

        return expenseParticipants.map { participant in
            TripPlannerExpenseBalance(
                participantId: participant.id,
                participantName: participant.name,
                amount: totals[participant.id, default: 0]
            )
        }
        .sorted {
            abs($0.amount) > abs($1.amount)
        }
    }

    private var categoryBreakdown: [TripPlannerExpenseCategoryBreakdown] {
        let total = expenses.reduce(0) { $0 + $1.totalAmount }
        guard total > 0.009 else { return [] }

        var groupedAmounts: [String: (amount: Double, tintColor: Color)] = [:]
        for expense in expenses {
            let key = expense.categoryDisplayTitle
            groupedAmounts[key, default: (0, expense.categoryTintColor)].amount += expense.totalAmount
        }

        return groupedAmounts.compactMap { title, info in
            guard info.amount > 0.009 else { return nil }
            return TripPlannerExpenseCategoryBreakdown(
                title: title,
                tintColor: info.tintColor,
                amount: info.amount,
                percentage: info.amount / total
            )
        }
        .sorted { $0.amount > $1.amount }
    }

    var body: some View {
        ZStack {
            Theme.pageBackground("travel2")
                .ignoresSafeArea()

            VStack(spacing: 0) {
                Theme.titleBanner(String(localized: "trip_planner.expenses.title"))

                ScrollView {
                    VStack(spacing: 18) {
                        TripPlannerReportingCurrencyControl(tripID: trip.id, fallback: initialCurrencyCode,
                            suggestedCodes: tripLocalCurrencyCodes + expenses.flatMap { [$0.entryCurrencyCode, $0.chargedCurrencyCode].compactMap { $0 } })

                        TripPlannerSectionCard(
                            title: String(localized: "trip_planner.expenses.outstanding_balances"),
                            subtitle: ""
                        ) {
                            if balances.isEmpty {
                                TripPlannerInfoCard(
                                    text: String(localized: "trip_planner.expenses.add_people_first"),
                                    systemImage: "person.2"
                                )
                            } else {
                                VStack(spacing: 10) {
                                    ForEach(balances) { balance in
                                        Button {
                                            selectedBalance = balance
                                        } label: {
                                            TripPlannerExpenseBalanceCard(balance: balance, currencyCode: currencyCode)
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityHint("View expenses and settle payments")
                                    }
                                }
                            }
                        }

                        if !categoryBreakdown.isEmpty {
                            TripPlannerSectionCard(
                                title: String(localized: "trip_planner.expenses.spending_breakdown"),
                                subtitle: ""
                            ) {
                                TripPlannerExpenseCategoryBreakdownView(
                                    breakdown: categoryBreakdown,
                                    totalSpent: expenses.reduce(0) { $0 + $1.totalAmount },
                                    currencyCode: currencyCode
                                )
                            }
                        }

                        TripPlannerSectionCard(
                            title: String(localized: "trip_planner.expenses.logged_expenses"),
                            subtitle: ""
                        ) {
                            if expenses.isEmpty {
                                TripPlannerInfoCard(
                                    text: String(localized: "trip_planner.expenses.none_yet"),
                                    systemImage: "creditcard"
                                )
                            } else {
                                VStack(spacing: 10) {
                                    ForEach(expenses) { expense in
                                        TripPlannerExpenseRow(
                                            expense: expense,
                                            participants: expenseParticipants,
                                            currencyCode: currencyCode,
                                            onEdit: {
                                                composerPresentation = TripPlannerExpenseComposerPresentation(expense: expense)
                                            }
                                        )
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, Theme.pageHorizontalInset)
                    .padding(.top, 18)
                    .padding(.bottom, 32)
                }
                .scrollIndicators(.hidden)
            }

            if let composerPresentation {
                TripPlannerExpenseComposerOverlay(
                    participants: expenseParticipants,
                    currencyCode: currencyCode,
                    suggestedCurrencyCodes: suggestedCurrencyCodes(for:),
                    existingExpense: composerPresentation.expense,
                    onClose: {
                        self.composerPresentation = nil
                    },
                    onDeleteExpense: composerPresentation.expense == nil ? nil : {
                        if let expense = composerPresentation.expense {
                            expenses.removeAll { $0.id == expense.id }
                            persistExpenses()
                        }
                        self.composerPresentation = nil
                    },
                    onSaveExpense: { expense in
                        if expenses.contains(where: { $0.id == expense.id }) {
                            updateExpense(expense)
                        } else {
                            expenses.insert(expense, at: 0)
                            persistExpenses()
                        }
                        self.composerPresentation = nil
                    }
                )
                .transition(.opacity.combined(with: .scale(scale: 0.97)))
                .zIndex(1)
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.92), value: composerPresentation != nil)
        .sheet(item: $selectedBalance) { balance in
            TripPlannerSettlementSheet(
                participant: balance,
                participants: expenseParticipants,
                currencyCode: currencyCode,
                expenses: $expenses,
                onSave: persistExpenses
            )
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(composerPresentation != nil)
        .onAppear {
            logCurrencyContext("appear")
        }
        .tripPlannerNavigationChrome(showsBackButton: composerPresentation == nil) {
            if composerPresentation == nil {
                Button {
                    composerPresentation = TripPlannerExpenseComposerPresentation(expense: nil)
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .bold))
                        .frame(width: 36, height: 22)
                    .foregroundStyle(.black)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(
                        Capsule()
                            .fill(Color.white.opacity(0.9))
                    )
                    .overlay(
                        Capsule()
                            .stroke(Color.black.opacity(0.12), lineWidth: 1)
                    )
                }
            }
        }
    }

    private func updateExpense(_ expense: TripPlannerExpense) {
        guard let index = expenses.firstIndex(where: { $0.id == expense.id }) else { return }
        expenses[index] = expense
        expenses = Self.sortedExpenses(expenses)
        persistExpenses()
    }

    private func suggestedCurrencyCodes(for date: Date) -> [String] {
        let calendar = Calendar.current
        let day = calendar.startOfDay(for: date)
        guard let dayIndex = trip.dayPlans.firstIndex(where: { calendar.isDate($0.date, inSameDayAs: day) }) else {
            return tripLocalCurrencyCodes
        }

        let plan = trip.dayPlans[dayIndex]
        let result: [String]
        if plan.kind == .travel {
            var codes: [String] = []

            if dayIndex > 0,
               let previousCode = countryCurrencyCode(for: trip.dayPlans[dayIndex - 1]) {
                codes.append(previousCode)
            }

            if dayIndex < trip.dayPlans.count - 1,
               let nextCode = countryCurrencyCode(for: trip.dayPlans[dayIndex + 1]) {
                codes.append(nextCode)
            }

            result = uniqueCurrencyCodes(codes.isEmpty ? tripLocalCurrencyCodes : codes)
        } else if let currencyCode = countryCurrencyCode(for: plan) {
            result = [currencyCode]
        } else {
            result = tripLocalCurrencyCodes
        }

        return result
    }

    private func countryCurrencyCode(for plan: TripPlannerDayPlan?) -> String? {
        guard let countryId = plan?.countryId?.uppercased() else { return nil }
        return countryCurrencyCodesByID[countryId]
    }

    private func uniqueCurrencyCodes(_ codes: [String]) -> [String] {
        var seen = Set<String>()
        return codes.compactMap { rawCode in
            guard let code = AppCurrencyCatalog.normalizedCode(rawCode),
                  seen.insert(code).inserted
            else {
                return nil
            }
            return code
        }
    }

    private func logCurrencyContext(_ context: String) {
        let mapping = countryCurrencyCodesByID
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: ",")
        TripPlannerDebugLog.probe(
            "TripPlannerExpensesEditor.currency_context",
            "context=\(context) trip=\(TripPlannerDebugLog.tripLabel(trip)) ids=\(trip.countryIds.joined(separator: ",")) map=\(mapping) locals=\(tripLocalCurrencyCodes.joined(separator: ","))"
        )
    }

    private func persistExpenses() {
        let sortedExpenses = Self.sortedExpenses(expenses)
        let tripWithChecklistUpdates = trip.applyingExpenseEditsToLinkedChecklistItems(sortedExpenses)
        let normalizedTrip = tripWithChecklistUpdates.normalizedForPersistence(currentUser: nil)
        expenses = Self.sortedExpenses(normalizedTrip.expenses)
        onSave(normalizedTrip)
    }

    static func sortedExpenses(_ expenses: [TripPlannerExpense]) -> [TripPlannerExpense] {
        expenses.sorted { lhs, rhs in
            if lhs.isSettled != rhs.isSettled {
                return !lhs.isSettled && rhs.isSettled
            }
            return lhs.date > rhs.date
        }
    }
}

private struct TripPlannerReportingCurrencyControl: View {
    @EnvironmentObject private var currencyPreferenceStore: CurrencyPreferenceStore
    let tripID: UUID
    let fallback: String
    var suggestedCodes: [String] = []
    @State private var rateText = ""
    @State private var editingCode: String?
    private var code: String {
        currencyPreferenceStore.reportingCurrency(for: tripID, fallback: fallback)
    }
    private var selectedCode: String {
        currencyPreferenceStore.tripReportingCurrencies[tripID.uuidString] ?? fallback
    }
    private var enteredRate: Double? {
        let value = Double(rateText.replacingOccurrences(of: Locale.current.decimalSeparator ?? ".", with: "."))
        return value.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }

    private var suggested: [String] {
        var seen = Set<String>()
        return (suggestedCodes + [currencyPreferenceStore.defaultCurrencyCode, selectedCode, "USD"])
            .compactMap { AppCurrencyCatalog.normalizedCode($0) }
            .filter { seen.insert($0).inserted }
    }

    private func currencyOption(_ option: String) -> some View {
        Button {
            currencyPreferenceStore.setReportingCurrency(option, for: tripID)
            editingCode = nil
        } label: {
            HStack {
                Text("\(option) \(AppCurrencyCatalog.symbol(for: option)) • \(AppCurrencyCatalog.displayName(for: option))")
                if selectedCode == option { Image(systemName: "checkmark") }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Trip totals currency")
                .font(.system(size: 13, weight: .semibold))
            Menu {
                Section(String(localized: "common.suggested")) {
                    ForEach(suggested, id: \.self) { currencyOption($0) }
                }
                Divider()
                ForEach(AppCurrencyCatalog.supportedCodes.filter { !suggested.contains($0) }, id: \.self) {
                    currencyOption($0)
                }
            } label: {
                HStack {
                    Text("\(code) \(AppCurrencyCatalog.symbol(for: code)) • \(AppCurrencyCatalog.displayName(for: code))")
                        .font(.system(size: 15, weight: .bold))
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down")
                }
                .padding(10)
                .background(.white.opacity(0.8), in: RoundedRectangle(cornerRadius: 12))
            }
            if selectedCode != code {
                Text("\(selectedCode) rate unavailable. Totals are shown in USD until a rate is available.")
                    .font(.caption)
            }
            Text(currencyPreferenceStore.tripRateDescription(for: selectedCode))
                .font(.caption)
            Text("Display conversion only. Saved expense rates stay fixed.")
                .font(.caption2)
                .foregroundStyle(.black.opacity(0.62))
            HStack {
                Button("Refresh rates") {
                    Task { await currencyPreferenceStore.refreshRatesIfNeeded(force: true) }
                }
                .disabled(currencyPreferenceStore.isRefreshingRates)
                Spacer()
                if selectedCode != "USD" {
                    Button("Edit rate") {
                        let rate = CurrencyConversion.convert(1, from: "USD", to: selectedCode,
                                                              snapshot: currencyPreferenceStore.tripExchangeRateSnapshot)
                        rateText = rate.map { String($0) } ?? ""
                        editingCode = selectedCode
                    }
                }
            }
            .font(.system(size: 13, weight: .bold))
            if let editingCode {
                Text("1 USD equals how many \(editingCode)?")
                    .font(.caption)
                TextField("Exchange rate", text: $rateText)
                    .keyboardType(.decimalPad)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Button("Use live rate") {
                        currencyPreferenceStore.setTripRateOverride(nil, for: editingCode)
                        self.editingCode = nil
                    }
                    Spacer()
                    Button("Cancel") { self.editingCode = nil }
                    Button("Apply") {
                        guard let enteredRate else { return }
                        currencyPreferenceStore.setTripRateOverride(enteredRate, for: editingCode)
                        self.editingCode = nil
                    }
                    .disabled(enteredRate == nil)
                }
                .font(.caption.bold())
            }
        }
        .foregroundStyle(.black)
        .padding(14)
        .background(Color.white.opacity(0.65), in: RoundedRectangle(cornerRadius: 16))
    }
}

private struct TripPlannerExpenseComposerPresentation: Identifiable {
    let id = UUID()
    let expense: TripPlannerExpense?
}

private struct TripPlannerExpenseBalanceCard: View {
    @EnvironmentObject private var currencyPreferenceStore: CurrencyPreferenceStore

    let balance: TripPlannerExpenseBalance
    let currencyCode: String

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(balance.participantName)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.black)

                Text(statusText)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(balanceColor.opacity(0.9))
            }

            Spacer()

            AppCurrencyAmountLabel(
                amount: TripPlannerCurrencyDisplay.amountFromUSD(
                    abs(balance.amount),
                    currencyCode: currencyCode,
                    snapshot: currencyPreferenceStore.tripExchangeRateSnapshot
                ),
                currencyCode: currencyCode,
                font: .system(size: 24, weight: .bold),
                fontSize: 24,
                color: balanceColor,
                minimumFractionDigits: 2
            )
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(balanceColor.opacity(0.6))
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(balanceBackground)
        )
    }

    private var statusText: String {
        if balance.isOwed { return String(localized: "trip_planner.expenses.should_receive") }
        if balance.owes { return String(localized: "trip_planner.expenses.still_owes") }
        return String(localized: "trip_planner.expenses.settled_up")
    }

    private var balanceColor: Color {
        if balance.isOwed { return Color(red: 0.12, green: 0.50, blue: 0.25) }
        if balance.owes { return Color(red: 0.72, green: 0.18, blue: 0.18) }
        return .black.opacity(0.68)
    }

    private var balanceBackground: Color {
        if balance.isOwed { return Color(red: 0.90, green: 0.97, blue: 0.90) }
        if balance.owes { return Color(red: 0.99, green: 0.91, blue: 0.91) }
        return Color.white.opacity(0.74)
    }
}

// A settlement records existing payments only. It never initiates a transfer
// or nets unrelated obligations to other group members.
private struct TripPlannerSettlementDebt: Identifiable {
    let expense: TripPlannerExpense
    let share: TripPlannerExpenseShare
    let isOutgoing: Bool
    let counterpartyID: String
    let counterpartyName: String
    var id: String { expense.id.uuidString + ":" + share.id.uuidString }
}

private struct TripPlannerSettlementSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var currencyPreferenceStore: CurrencyPreferenceStore
    let participant: TripPlannerExpenseBalance
    let participants: [TripPlannerExpenseParticipant]
    let currencyCode: String
    @Binding var expenses: [TripPlannerExpense]
    let onSave: () -> Void
    @State private var confirmsAll = false

    private var debts: [TripPlannerSettlementDebt] {
        expenses.flatMap { expense in
            expense.shares.compactMap { share -> TripPlannerSettlementDebt? in
                guard share.participantId != expense.paidById,
                      share.amountOwed > 0,
                      share.participantId == participant.participantId || expense.paidById == participant.participantId
                else { return nil }
                let outgoing = share.participantId == participant.participantId
                let otherID = outgoing ? expense.paidById : share.participantId
                let otherName = participants.first(where: { $0.id == otherID })?.name
                    ?? (outgoing ? expense.paidByName : share.participantName)
                return TripPlannerSettlementDebt(expense: expense, share: share, isOutgoing: outgoing,
                    counterpartyID: otherID, counterpartyName: otherName)
            }
        }.sorted { $0.expense.date > $1.expense.date }
    }

    private var openDebts: [TripPlannerSettlementDebt] { debts.filter { !$0.share.isPaid } }
    private var settledDebts: [TripPlannerSettlementDebt] { debts.filter { $0.share.isPaid } }
    private var netUSD: Double {
        openDebts.reduce(0) { $0 + ($1.isOutgoing ? -$1.share.amountOwed : $1.share.amountOwed) }
    }

    private var counterparties: [String] {
        // Sort by name with stable fallback and group opposing debts together.
        let ids = Set(openDebts.map(\.counterpartyID))
        return ids.sorted { lhs, rhs in
            let a = openDebts.first { $0.counterpartyID == lhs }?.counterpartyName ?? lhs
            let b = openDebts.first { $0.counterpartyID == rhs }?.counterpartyName ?? rhs
            return a == b ? lhs < rhs : a.localizedCaseInsensitiveCompare(b) == .orderedAscending
        }
    }

    private func amount(_ usd: Double) -> String {
        TripPlannerCurrencyDisplay.stringFromUSD(abs(usd), currencyCode: currencyCode,
            snapshot: currencyPreferenceStore.tripExchangeRateSnapshot, minimumFractionDigits: 2)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(netUSD < -0.009 ? "Net amount owed" : netUSD > 0.009 ? "Net amount to receive" : "Net balance")
                            .font(.subheadline.weight(.semibold))
                        Text(amount(netUSD))
                            .font(.system(size: 31, weight: .bold))
                            .foregroundStyle(netUSD < -0.009 ? Color.red : Color.green)
                        if !openDebts.isEmpty {
                            Text("Mark payments individually or confirm all payments have been settled.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .background(Color.white.opacity(0.86), in: RoundedRectangle(cornerRadius: 18))

                    if openDebts.isEmpty {
                        Label("All payments settled", systemImage: "checkmark.circle.fill")
                            .font(.headline)
                            .foregroundStyle(.green)
                            .padding(12)
                    } else {
                        Button {
                            confirmsAll = true
                        } label: {
                            Label("Mark all payments settled", systemImage: "checkmark.circle")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding(14)
                                .background(Color.black, in: RoundedRectangle(cornerRadius: 16))
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                        ForEach(counterparties, id: \.self) { otherID in
                            let items = openDebts.filter { $0.counterpartyID == otherID }
                            let net = items.reduce(0) { $0 + ($1.isOutgoing ? -$1.share.amountOwed : $1.share.amountOwed) }
                            VStack(alignment: .leading, spacing: 10) {
                                Text(items.first?.counterpartyName ?? "Traveler").font(.headline)
                                Text(net < -0.009 ? "Net to pay: " + amount(net) : net > 0.009 ? "Net to receive: " + amount(net) : "Net zero — payments still open")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                ForEach(items) { debt in debtRow(debt) }
                            }
                            .padding(14)
                            .background(Color.white.opacity(0.86), in: RoundedRectangle(cornerRadius: 16))
                        }
                    }

                    if !settledDebts.isEmpty {
                        DisclosureGroup("Settled payments (\(settledDebts.count))") {
                            VStack(spacing: 10) {
                                ForEach(settledDebts) { debt in debtRow(debt) }
                            }
                            .padding(.top, 10)
                        }
                        .padding(14)
                        .background(Color.white.opacity(0.86), in: RoundedRectangle(cornerRadius: 16))
                        .tint(.black)
                    }
                }
                .padding(16)
                .padding(.bottom, 20)
            }
            .background(Color(red: 0.98, green: 0.95, blue: 0.89).ignoresSafeArea())
            .foregroundStyle(.black)
            .navigationTitle(participant.participantName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.fontWeight(.bold)
                }
            }
            .confirmationDialog("Mark all payments settled?", isPresented: $confirmsAll, titleVisibility: .visible) {
                Button("Confirm settled") { change(openDebts, paid: true) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Only confirm if every open payment involving \(participant.participantName) has been paid or mutually settled with the listed travelers. No money will be transferred.")
            }
        }
        .presentationDetents([.large])
    }

    private func debtRow(_ debt: TripPlannerSettlementDebt) -> some View {
        Button {
            change([debt], paid: !debt.share.isPaid)
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(debt.expense.title).font(.subheadline.weight(.semibold))
                    Text((debt.isOutgoing ? "To " : "From ") + debt.counterpartyName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(AppDateFormatting.dateString(from: debt.expense.date, dateStyle: .medium))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)
                VStack(alignment: .trailing, spacing: 4) {
                    let originalShare = debt.expense.recordedShareDisplay(debt.share.amountOwed)
                    Text(AppCurrencyFormatter.string(amount: originalShare.amount, currencyCode: originalShare.currencyCode, minimumFractionDigits: 2))
                        .font(.subheadline.bold()).lineLimit(1).minimumScaleFactor(0.65)
                    if originalShare.currencyCode != currencyCode {
                        Text(amount(debt.share.amountOwed)).font(.caption2).foregroundStyle(.secondary)
                    }
                    Label(debt.share.isPaid ? "Paid" : "Mark paid",
                          systemImage: debt.share.isPaid ? "checkmark.circle.fill" : "circle")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(debt.share.isPaid ? Color.green : Color.primary)
                }
            }
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(debt.share.isPaid ? "Mark unpaid" : "Mark paid")
    }

    private func change(_ debts: [TripPlannerSettlementDebt], paid: Bool) {
        let grouped = Dictionary(grouping: debts, by: { $0.expense.id })
        expenses = expenses.map { expense in
            guard let items = grouped[expense.id] else { return expense }
            return expense.withSettlement(for: Set(items.map { $0.share.id }), paid: paid)
        }
        onSave()
    }
}

private struct TripPlannerExpenseComposerOverlay: View {
    @EnvironmentObject private var currencyPreferenceStore: CurrencyPreferenceStore

    let participants: [TripPlannerExpenseParticipant]
    let currencyCode: String
    let suggestedCurrencyCodes: (Date) -> [String]
    let existingExpense: TripPlannerExpense?
    let onClose: () -> Void
    let onDeleteExpense: (() -> Void)?
    let onSaveExpense: (TripPlannerExpense) -> Void

    @State private var title = ""
    @State private var amountText = ""
    @State private var recordsActualCharge = false
    @State private var chargedAmountText = ""
    @State private var chargedCurrencyCode = "USD"
    @State private var initialEntryAmountText: String?
    @State private var initialEntryCurrencyCode: String?
    @State private var restoringLegacyReceipt = false
    @State private var legacyRateExplicitlyChanged = false
    @State private var expenseRate: TripPlannerLockedExpenseRate?
    @State private var showsRateDetails = false
    @State private var manualRateText = ""
    @State private var entryCurrencyCode: String
    @State private var category: TripPlannerExpenseCategory = .other
    @State private var customCategoryName = ""
    @State private var selectedPayerId: String = ""
    @State private var splitMode: TripPlannerExpenseSplitMode = .everyone
    @State private var expenseDate = Date()
    @State private var selectedParticipantIds: Set<String> = []
    @State private var shareStates: [String: TripPlannerExpenseShareDraftState] = [:]
    @State private var isShowingCustomCategoryPrompt = false
    @State private var isShowingDeleteConfirmation = false

    init(
        participants: [TripPlannerExpenseParticipant],
        currencyCode: String,
        suggestedCurrencyCodes: @escaping (Date) -> [String] = { _ in [] },
        existingExpense: TripPlannerExpense? = nil,
        onClose: @escaping () -> Void,
        onDeleteExpense: (() -> Void)? = nil,
        onSaveExpense: @escaping (TripPlannerExpense) -> Void
    ) {
        self.participants = participants
        self.currencyCode = currencyCode
        self.suggestedCurrencyCodes = suggestedCurrencyCodes
        self.existingExpense = existingExpense
        self.onClose = onClose
        self.onDeleteExpense = onDeleteExpense
        self.onSaveExpense = onSaveExpense
        _title = State(initialValue: existingExpense?.title ?? "")
        let resolvedEntryCode = existingExpense?.entryCurrencyCode
            ?? (suggestedCurrencyCodes(existingExpense?.date ?? Date()).count == 1
                ? suggestedCurrencyCodes(existingExpense?.date ?? Date()).first ?? currencyCode : currencyCode)
        // Historical non-USD entries have their entry code, but the exact
        // receipt amount may not exist. Keep the code and use a blank field
        // until the traveler explicitly restores a receipt.
        _entryCurrencyCode = State(initialValue: resolvedEntryCode)
        let resolvedChargedCode = existingExpense?.chargedCurrencyCode ?? CurrencyPreferenceStore.persistedDefaultCurrencyCode()
        _chargedCurrencyCode = State(initialValue: resolvedChargedCode)
        _recordsActualCharge = State(initialValue: existingExpense?.chargedAmount != nil)
        _chargedAmountText = State(initialValue: existingExpense?.chargedAmount.map { AppCurrencyFormatter.editableText(amount: $0, currencyCode: resolvedChargedCode, locale: .current) } ?? "")
        if let existingExpense {
            _amountText = State(
                initialValue: existingExpense.originalAmount.map {
                    AppCurrencyFormatter.editableText(amount: $0, currencyCode: resolvedEntryCode, locale: .current)
                } ?? (existingExpense.entryCurrencyCode == "USD" && existingExpense.chargedAmount == nil
                    ? AppCurrencyFormatter.editableText(amount: existingExpense.totalAmount, currencyCode: "USD", locale: .current)
                    : "")
            )
            _category = State(initialValue: existingExpense.category)
            _customCategoryName = State(initialValue: existingExpense.customCategoryName ?? "")
            _selectedPayerId = State(initialValue: existingExpense.paidById)
            _splitMode = State(initialValue: existingExpense.splitMode)
            _expenseDate = State(initialValue: existingExpense.date)
            _selectedParticipantIds = State(initialValue: Set(existingExpense.participantIds))
            _shareStates = State(
                initialValue: Dictionary(
                    uniqueKeysWithValues: existingExpense.shares.map {
                        (
                            $0.participantId,
                            TripPlannerExpenseShareDraftState(isPaid: $0.isPaid, paymentMethod: $0.paymentMethod)
                        )
                    }
                )
            )
        } else {
            _amountText = State(initialValue: "")
            _category = State(initialValue: .other)
            _customCategoryName = State(initialValue: "")
            _selectedPayerId = State(initialValue: "")
            _splitMode = State(initialValue: TripPlannerExpenseCategory.other.suggestedSplitMode)
            _expenseDate = State(initialValue: Date())
            _selectedParticipantIds = State(initialValue: [])
            _shareStates = State(initialValue: [:])
        }
    }

    private var canSaveExpense: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (usesLegacyLedgerOnly || parsedAmount != nil)
            && ledgerAmount?.isFinite == true
            && !draftShares.isEmpty
            && !selectedBeneficiaryIds.isEmpty
            && !selectedPayerId.isEmpty
    }

    private var parsedAmount: Double? {
        positiveAmount(amountText)
    }

    private func positiveAmount(_ text: String) -> Double? {
        let value = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: Locale.current.decimalSeparator ?? ".", with: "."))
        return value.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }

    private var actualAmount: Double? {
        if usesLegacyLedgerOnly { return existingExpense?.totalAmount }
        guard let amount = recordsActualCharge ? positiveAmount(chargedAmountText) : parsedAmount else { return nil }
        let scale = pow(10.0, Double(AppCurrencyCatalog.minorUnitDigits(for: actualCode)))
        guard (amount * scale).isFinite, abs(amount * scale - (amount * scale).rounded()) < 0.0001 else { return nil }
        return amount
    }
    private var actualCode: String { usesLegacyLedgerOnly ? "USD" : (recordsActualCharge ? chargedCurrencyCode : entryCurrencyCode) }

    private var ledgerAmount: Double? {
        if usesLegacyLedgerOnly { return existingExpense?.totalAmount }
        guard parsedAmount != nil, let actualAmount,
              let rate = effectiveExpenseRate, rate.currencyCode == actualCode
        else { return nil }
        if preservesHistoricalLedgerWhenRestoring { return existingExpense?.totalAmount }
        if isLegacyAmount, !recordsActualCharge, actualCode == "USD",
           initialEntryAmountText.flatMap(positiveAmount) == parsedAmount,
           let existingExpense {
            return existingExpense.totalAmount
        }
        if let existingExpense, savedActualCode == actualCode,
           let storedAmount = existingExpense.chargedAmount ?? existingExpense.originalAmount,
           storedAmount == actualAmount, storedAmount > 0,
           rate.usdPerUnit == (existingExpense.ledgerExchangeRate ?? existingExpense.totalAmount / storedAmount) {
            return existingExpense.totalAmount
        }
        return TripPlannerLockedExpenseRate.convertToUSD(amount: actualAmount, rate: rate.usdPerUnit)
    }

    private var savedActualCode: String? {
        guard let existingExpense else { return nil }
        return existingExpense.chargedCurrencyCode
            ?? (existingExpense.originalAmount == nil ? "USD" : existingExpense.entryCurrencyCode)
    }

    private func suggestedRate(for code: String, preferSaved: Bool = true) -> TripPlannerLockedExpenseRate? {
        if code == "USD" {
            return TripPlannerLockedExpenseRate(currencyCode: code, usdPerUnit: 1, source: "USD charge (no conversion)")
        }
        if preferSaved, let existingExpense, savedActualCode == code,
           let charged = existingExpense.chargedAmount ?? existingExpense.originalAmount, charged > 0 {
            let rate = existingExpense.ledgerExchangeRate ?? existingExpense.totalAmount / charged
            if rate.isFinite, rate > 0 {
                return TripPlannerLockedExpenseRate(currencyCode: code, usdPerUnit: rate,
                    source: existingExpense.ledgerExchangeRateSource ?? "Previously recorded expense rate")
            }
        }
        guard let snapshot = currencyPreferenceStore.exchangeRateSnapshot,
              let rate = CurrencyConversion.convert(1, from: code, to: "USD", snapshot: snapshot)
        else { return nil }
        let date = snapshot.publishedAt ?? snapshot.fetchedAt
        return TripPlannerLockedExpenseRate(currencyCode: code, usdPerUnit: rate,
            source: "ExchangeRate-API • " + AppDateFormatting.dateString(from: date, dateStyle: .medium))
    }

    private func loadExpenseRate(preferSaved: Bool = true) {
        expenseRate = suggestedRate(for: actualCode, preferSaved: preferSaved)
        manualRateText = effectiveExpenseRate.map {
            AppCurrencyFormatter.numberText(amount: $0.usdPerUnit, locale: .current, maximumFractionDigits: 12)
                .replacingOccurrences(of: Locale.current.groupingSeparator ?? ",", with: "")
        } ?? ""
    }

    private var isLegacyAmount: Bool {
        existingExpense != nil && existingExpense?.originalAmount == nil && existingExpense?.chargedAmount == nil
    }

    private var missingHistoricalReceipt: Bool {
        isLegacyAmount && existingExpense?.entryCurrencyCode != "USD"
    }

    private var usesLegacyLedgerOnly: Bool { missingHistoricalReceipt && !restoringLegacyReceipt }

    private var preservesHistoricalLedgerWhenRestoring: Bool {
        missingHistoricalReceipt && restoringLegacyReceipt && !recordsActualCharge
            && actualCode != "USD" && !legacyRateExplicitlyChanged
    }

    private var effectiveExpenseRate: TripPlannerLockedExpenseRate? {
        if preservesHistoricalLedgerWhenRestoring {
            guard let original = parsedAmount, let total = existingExpense?.totalAmount,
                  original > 0, total.isFinite, total > 0 else { return nil }
            return TripPlannerLockedExpenseRate(currencyCode: actualCode, usdPerUnit: total / original,
                source: "Recovered from recorded USD value")
        }
        return expenseRate
    }

    @ViewBuilder
    private var historicalReceiptInfo: some View {
        if let existingExpense {
            let display = existingExpense.receiptDisplay(snapshot: currencyPreferenceStore.exchangeRateSnapshot)
            VStack(alignment: .leading, spacing: 6) {
                Text(existingExpense.entryCurrencyCode.map {
                    "Original currency: " + $0 + " • " + AppCurrencyCatalog.displayName(for: $0)
                } ?? "Original currency not saved")
                    .font(.system(size: 14, weight: .bold))
                if display.kind == .estimated, let amount = display.amount {
                    Text("Estimated receipt: ≈ " + AppCurrencyFormatter.string(amount: amount,
                        currencyCode: display.currencyCode, minimumFractionDigits: 2))
                        .font(.subheadline.weight(.semibold))
                }
                Text("Recorded: " + AppCurrencyFormatter.string(amount: existingExpense.totalAmount,
                    currencyCode: "USD", minimumFractionDigits: 2))
                    .font(.caption.weight(.semibold))
                Text("This older expense did not save the exact receipt amount. You can restore it without changing the recorded balance.")
                    .font(.caption)
                    .foregroundStyle(.black.opacity(0.65))
                Button("Enter original receipt amount") {
                    restoringLegacyReceipt = true
                    amountText = ""
                    legacyRateExplicitlyChanged = false
                }
                .font(.subheadline.bold())
            }
            .foregroundStyle(.black)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(.white.opacity(0.68), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    @ViewBuilder
    private var expenseRateControl: some View {
        if actualCode != "USD" {
            DisclosureGroup(isExpanded: $showsRateDetails) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("1 \(actualCode) equals how many USD?")
                        .font(.caption.weight(.semibold))
                    HStack {
                        TextField("USD per \(actualCode)", text: $manualRateText)
                            .keyboardType(.decimalPad)
                            .textFieldStyle(.roundedBorder)
                        Button("Apply") {
                            guard let rate = positiveAmount(manualRateText), rate <= 1_000_000 else { return }
                            legacyRateExplicitlyChanged = true
                            expenseRate = TripPlannerLockedExpenseRate(currencyCode: actualCode, usdPerUnit: rate, source: "Manual expense rate")
                        }
                        .disabled(positiveAmount(manualRateText).map { $0 > 1_000_000 } ?? true)
                        .font(.caption.bold())
                    }
                    Button("Use latest rate") {
                        let code = actualCode
                        Task {
                            await currencyPreferenceStore.refreshRatesIfNeeded(force: true)
                            guard code == actualCode else { return }
                            legacyRateExplicitlyChanged = true
                            loadExpenseRate(preferSaved: false)
                        }
                    }
                    .font(.caption.bold())
                    .disabled(currencyPreferenceStore.isRefreshingRates)
                    Text("This rate is saved with this expense. Changing trip totals currency or refreshing rates won't change its recorded USD value.")
                        .font(.caption)
                        .foregroundStyle(.black.opacity(0.65))
                    if existingExpense?.shares.contains(where: { $0.isPaid && $0.participantId != existingExpense?.paidById }) == true {
                        Text("Editing this rate changes the recorded shares; existing payment statuses stay marked as recorded.")
                            .font(.caption)
                            .foregroundStyle(.black.opacity(0.65))
                    }
                }
                .padding(.top, 8)
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Expense exchange rate").font(.system(size: 13, weight: .bold))
                    if let rate = effectiveExpenseRate, rate.currencyCode == actualCode {
                        Text("1 \(actualCode) = \(AppCurrencyFormatter.numberText(amount: rate.usdPerUnit, maximumFractionDigits: 10)) USD")
                            .font(.caption.weight(.semibold))
                        Text(rate.source).font(.caption2).foregroundStyle(.black.opacity(0.65))
                    } else {
                        Text("Unavailable — tap to enter a rate").font(.caption).foregroundStyle(.red)
                    }
                }
            }
            .tint(.black)
            .foregroundStyle(.black)
            .padding(12)
            .background(Color.white.opacity(0.68), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private var selectedBeneficiaryIds: [String] {
        switch splitMode {
        case .everyone:
            return participants.map(\.id)
        case .selectedPeople:
            return Array(selectedParticipantIds)
        }
    }

    private var selectedPayer: TripPlannerExpenseParticipant? {
        participants.first(where: { $0.id == selectedPayerId })
    }

    private var selectedBeneficiaries: [TripPlannerExpenseParticipant] {
        participants.filter { selectedBeneficiaryIds.contains($0.id) }
    }

    private var payerMenuLabel: some View {
        Group {
            if let selectedPayer {
                TripPlannerExpenseInlineParticipantBadge(participant: selectedPayer)
            } else {
                Text(String(localized: "trip_planner.expenses.paid_by"))
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.black)
            }
        }
    }

    private var draftShares: [TripPlannerExpenseShare] {
        let amount = actualAmount ?? 0
        let beneficiaries = selectedBeneficiaries
        guard !beneficiaries.isEmpty else { return [] }
        let amounts = TripPlannerExpenseMath.equalShares(
            amount: amount, fractionDigits: AppCurrencyCatalog.minorUnitDigits(for: actualCode),
            count: beneficiaries.count
        )
        guard amounts.count == beneficiaries.count else { return [] }
        return beneficiaries.enumerated().map { index, participant in
            let isPayer = participant.id == selectedPayerId
            let state = shareStates[participant.id] ?? TripPlannerExpenseShareDraftState(isPaid: false, paymentMethod: nil)
            return TripPlannerExpenseShare(
                id: existingExpense?.shares.first(where: { $0.participantId == participant.id })?.id ?? UUID(uuidString: participant.id) ?? UUID(),
                participantId: participant.id,
                participantName: participant.name,
                participantUsername: participant.username,
                amountOwed: amounts[index],
                isPaid: isPayer || state.isPaid,
                paymentMethod: isPayer ? .manual : state.paymentMethod
            )
        }
    }

    private var selectedCategoryLabel: String {
        let trimmedCustom = customCategoryName.trimmingCharacters(in: .whitespacesAndNewlines)
        if category == .other, !trimmedCustom.isEmpty {
            return trimmedCustom
        }
        return category.title
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.22)
                .ignoresSafeArea()
                .onTapGesture {
                    onClose()
                }

            VStack(spacing: 0) {
                HStack(alignment: .center, spacing: 12) {
                    Button {
                        onClose()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.black.opacity(0.82))
                            .frame(width: 34, height: 34)
                            .background(Circle().fill(Color.white.opacity(0.82)))
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button(existingExpense == nil ? String(localized: "common.add") : String(localized: "common.save")) {
                        saveExpense()
                    }
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.black)
                    .opacity(canSaveExpense ? 1 : 0.45)
                    .disabled(!canSaveExpense)
                }
                .padding(.bottom, 14)

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Expense name (required)")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(.black)
                            TextField("e.g. Campervan rental", text: $title)
                                .font(.system(size: 19, weight: .semibold))
                                .foregroundStyle(.black)
                                .padding(14)
                                .background(.white, in: RoundedRectangle(cornerRadius: 14))
                                .accessibilityIdentifier("expenseTitle")
                        }
                        HStack {
                            Text("Date")
                                .font(.system(size: 14, weight: .semibold))
                            Spacer()

                            DatePicker(
                                "",
                                selection: $expenseDate,
                                displayedComponents: .date
                            )
                            .labelsHidden()
                            .datePickerStyle(.compact)
                            .tint(.black)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .fill(Color.white.opacity(0.84))
                            )
                        }

                        VStack(alignment: .leading, spacing: 12) {
                            if usesLegacyLedgerOnly {
                                historicalReceiptInfo
                            } else {
                            TripPlannerCurrencyInput(
                                title: "Original receipt amount",
                                currencyCode: entryCurrencyCode,
                                currencySelection: $entryCurrencyCode,
                                suggestedCurrencyCodes: [
                                    currencyPreferenceStore.defaultCurrencyCode
                                ] + suggestedCurrencyCodes(expenseDate).map(Optional.some),
                                text: $amountText,
                                placeholder: "0.00"
                            )

                            if missingHistoricalReceipt {
                                HStack {
                                    Text("Enter the exact value from your receipt. Changing the USD charge or rate changes the recorded balance.")
                                        .font(.caption)
                                        .foregroundStyle(.black.opacity(0.65))
                                    Spacer(minLength: 4)
                                    Button("Cancel") {
                                        recordsActualCharge = false
                                        restoringLegacyReceipt = false
                                        amountText = ""
                                    }
                                    .font(.caption.bold())
                                }
                            }
                            Toggle("I was charged a different amount / currency", isOn: $recordsActualCharge)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.black)
                                .tint(.black)
                            if recordsActualCharge {
                                TripPlannerCurrencyInput(
                                    title: "Actual amount paid",
                                    currencyCode: chargedCurrencyCode,
                                    currencySelection: $chargedCurrencyCode,
                                    suggestedCurrencyCodes: [currencyPreferenceStore.defaultCurrencyCode, entryCurrencyCode],
                                    text: $chargedAmountText,
                                    placeholder: "0.00"
                                )
                                Text("Balances use the actual charged amount. The receipt amount is saved separately.")
                                    .font(.caption)
                                    .foregroundStyle(.black.opacity(0.7))
                                if let receipt = parsedAmount, let charge = actualAmount {
                                    Text("1 \(entryCurrencyCode) = \(AppCurrencyFormatter.numberText(amount: charge / receipt, maximumFractionDigits: 8)) \(chargedCurrencyCode) • Actual transaction rate")
                                        .font(.caption)
                                }
                            }
                            expenseRateControl
                            if actualAmount != nil && ledgerAmount == nil {
                                Text("Exchange rate unavailable for \(actualCode). Open Expense exchange rate to enter one.")
                                    .font(.caption.bold())
                                    .foregroundStyle(.red)
                            }
                            }

                            VStack(alignment: .leading, spacing: 6) {
                                Text("trip_planner.expenses.category")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(.black.opacity(0.72))

                                Menu {
                                    ForEach(TripPlannerExpenseCategory.allCases) { category in
                                        Button(category.title) {
                                            self.category = category
                                            self.customCategoryName = ""
                                        }
                                    }

                                    Button(String(localized: "trip_planner.expenses.custom_category")) {
                                        isShowingCustomCategoryPrompt = true
                                    }
                                } label: {
                                    HStack(spacing: 8) {
                                        Text(selectedCategoryLabel)
                                            .font(.system(size: 14, weight: .bold))
                                            .foregroundStyle(.black)

                                        Spacer(minLength: 0)

                                        Image(systemName: "chevron.down")
                                            .font(.system(size: 12, weight: .bold))
                                            .foregroundStyle(.black.opacity(0.48))
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 12)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(
                                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                                            .fill(Color.white.opacity(0.84))
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        HStack(alignment: .center, spacing: 12) {
                            Text("trip_planner.expenses.paid_by")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.black.opacity(0.72))

                            Menu {
                                ForEach(participants) { participant in
                                    Button(participant.name) {
                                        selectedPayerId = participant.id
                                    }
                                }
                            } label: {
                                payerMenuLabel
                            }
                            .buttonStyle(.plain)
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            Picker(String(localized: "trip_planner.expenses.split"), selection: $splitMode) {
                                ForEach(TripPlannerExpenseSplitMode.allCases) { mode in
                                    Text(mode.title).tag(mode)
                                }
                            }
                            .pickerStyle(.segmented)

                            if splitMode == .selectedPeople {
                                TripPlannerExpenseParticipantGrid(
                                    participants: participants,
                                    selectedIDs: selectedParticipantIds,
                                    onToggle: { id in
                                        if selectedParticipantIds.contains(id) {
                                            selectedParticipantIds.remove(id)
                                        } else {
                                            selectedParticipantIds.insert(id)
                                        }
                                    }
                                )
                            }
                        }

                        VStack(alignment: .leading, spacing: 10) {
                            Text("trip_planner.expenses.shared_by")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.black.opacity(0.72))

                            if draftShares.isEmpty {
                                Text("trip_planner.expenses.no_one_owes")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(.black.opacity(0.58))
                                    .padding(.horizontal, 2)
                            } else {
                                VStack(spacing: 8) {
                                    ForEach(draftShares) { share in
                                        TripPlannerExpenseShareEditorRow(
                                            share: share,
                                            currencyCode: actualCode,
                                            isPayer: share.participantId == selectedPayerId,
                                            participant: participants.first(where: { $0.id == share.participantId }),
                                            onUpdate: { isPaid in
                                                shareStates[share.participantId] = TripPlannerExpenseShareDraftState(
                                                    isPaid: isPaid,
                                                    paymentMethod: isPaid ? .manual : nil
                                                )
                                            }
                                        )
                                    }
                                }
                            }
                        }

                        if onDeleteExpense != nil {
                            Button(role: .destructive) {
                                isShowingDeleteConfirmation = true
                            } label: {
                                Text("trip_planner.expenses.delete_expense")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(Color(red: 0.72, green: 0.18, blue: 0.18))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                                    .background(
                                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                                            .fill(Color.white.opacity(0.84))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                                            .stroke(Color(red: 0.72, green: 0.18, blue: 0.18).opacity(0.18), lineWidth: 1)
                                    )
                            }
                            .buttonStyle(.plain)
                            .padding(.top, 4)
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
            .padding(22)
            .frame(maxWidth: min(UIScreen.main.bounds.width - 32, 620))
            .frame(maxHeight: min(UIScreen.main.bounds.height - 64, 760))
            .background(
                RoundedRectangle(cornerRadius: 30, style: .continuous)
                    .fill(Color(red: 0.98, green: 0.95, blue: 0.88).opacity(0.98))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 30, style: .continuous)
                    .stroke(Color.white.opacity(0.65), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.18), radius: 24, y: 10)
            .padding(.horizontal, 16)
            .padding(.vertical, 32)

            if isShowingCustomCategoryPrompt {
                TripPlannerCustomExpenseCategoryPrompt(
                    initialValue: customCategoryName,
                    onCancel: {
                        isShowingCustomCategoryPrompt = false
                    },
                    onSave: { name in
                        customCategoryName = name
                        category = .other
                        isShowingCustomCategoryPrompt = false
                    }
                )
                .zIndex(2)
            }

            if isShowingDeleteConfirmation {
                TripPlannerExpenseDeleteConfirmationPrompt(
                    onCancel: {
                        isShowingDeleteConfirmation = false
                    },
                    onDelete: {
                        isShowingDeleteConfirmation = false
                        onDeleteExpense?()
                    }
                )
                .zIndex(3)
            }
        }
        .onAppear {
            if initialEntryCurrencyCode == nil {
                initialEntryCurrencyCode = entryCurrencyCode
                initialEntryAmountText = amountText
            }
            entryCurrencyCode = AppCurrencyCatalog.normalizedCode(entryCurrencyCode) ?? currencyCode
            if expenseRate == nil { loadExpenseRate() }
            if selectedPayerId.isEmpty {
                selectedPayerId = participants.first(where: { $0.id == SupabaseManager.shared.currentUserId?.uuidString })?.id ?? participants.first?.id ?? ""
            }
            if selectedParticipantIds.isEmpty {
                if category.suggestedSplitMode == .selectedPeople, let firstParticipant = participants.first {
                    selectedParticipantIds = [firstParticipant.id]
                } else {
                    selectedParticipantIds = Set(participants.map(\.id))
                }
            }
            normalizeShareStates()
        }
        .onChange(of: selectedPayerId) { oldPayerId, newPayerId in
            if !oldPayerId.isEmpty && oldPayerId != newPayerId {
                shareStates[oldPayerId] = TripPlannerExpenseShareDraftState(isPaid: false, paymentMethod: nil)
            }
            if splitMode == .selectedPeople, selectedParticipantIds.isEmpty, !newPayerId.isEmpty {
                selectedParticipantIds = [newPayerId]
            }
            normalizeShareStates()
        }
        .onChange(of: splitMode) { _, _ in
            normalizeShareStates()
        }
        .onChange(of: selectedParticipantIds) { _, _ in
            normalizeShareStates()
        }
        .onChange(of: amountText) { _, _ in
            if preservesHistoricalLedgerWhenRestoring { loadExpenseRate() }
            normalizeShareStates()
        }
        .onChange(of: actualCode) { _, _ in
            legacyRateExplicitlyChanged = false
            loadExpenseRate()
        }
        .onChange(of: currencyPreferenceStore.exchangeRateSnapshot) { _, _ in
            // Only fill a missing rate after a background fetch; never replace a locked one.
            if expenseRate == nil { loadExpenseRate() }
        }
    }

    private func saveExpense() {
        guard
            usesLegacyLedgerOnly || parsedAmount != nil,
            let payer = participants.first(where: { $0.id == selectedPayerId })
        else {
            return
        }

        let beneficiaries = selectedBeneficiaries
        guard let amountInUSD = ledgerAmount, let actualAmount, actualAmount > 0 else { return }
        let keepLegacy = usesLegacyLedgerOnly
        let unchangedAllocation = existingExpense?.totalAmount == amountInUSD &&
            Set(existingExpense?.participantIds ?? []) == Set(beneficiaries.map(\.id)) &&
            existingExpense?.paidById == payer.id
        let convertedShares = draftShares.map { share in
            TripPlannerExpenseShare(
                id: share.id,
                participantId: share.participantId,
                participantName: share.participantName,
                participantUsername: share.participantUsername,
                amountOwed: unchangedAllocation
                    ? (existingExpense?.shares.first(where: { $0.participantId == share.participantId })?.amountOwed
                       ?? (share.participantId == payer.id ? existingExpense?.payerShare?.amountOwed : nil)
                       ?? share.amountOwed / actualAmount * amountInUSD)
                    : share.amountOwed / actualAmount * amountInUSD,
                isPaid: share.isPaid,
                paymentMethod: share.paymentMethod
            )
        }

        onSaveExpense(
            TripPlannerExpense(
                id: existingExpense?.id ?? UUID(),
                linkedChecklistItemId: existingExpense?.linkedChecklistItemId,
                category: category,
                customCategoryName: customCategoryName,
                entryCurrencyCode: keepLegacy ? existingExpense?.entryCurrencyCode : entryCurrencyCode,
                originalAmount: keepLegacy ? existingExpense?.originalAmount : parsedAmount,
                chargedAmount: recordsActualCharge ? actualAmount : nil,
                chargedCurrencyCode: recordsActualCharge ? chargedCurrencyCode : nil,
                ledgerExchangeRate: keepLegacy ? existingExpense?.ledgerExchangeRate : effectiveExpenseRate?.usdPerUnit,
                ledgerExchangeRateSource: keepLegacy ? existingExpense?.ledgerExchangeRateSource : effectiveExpenseRate?.source,
                title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                totalAmount: amountInUSD,
                paidById: payer.id,
                paidByName: payer.name,
                paidByUsername: payer.username,
                splitMode: splitMode,
                date: expenseDate,
                participantIds: beneficiaries.map(\.id),
                participantNames: beneficiaries.map(\.name),
                shares: convertedShares
            )
        )
    }

    private func normalizeShareStates() {
        let validIDs = Set(draftShares.map(\.participantId))
        shareStates = shareStates.filter { validIDs.contains($0.key) }
        for share in draftShares where shareStates[share.participantId] == nil {
            shareStates[share.participantId] = TripPlannerExpenseShareDraftState(
                isPaid: share.isPaid,
                paymentMethod: share.paymentMethod
            )
        }
    }
}

private struct TripPlannerExpenseRow: View {
    @EnvironmentObject private var currencyPreferenceStore: CurrencyPreferenceStore

    let expense: TripPlannerExpense
    let participants: [TripPlannerExpenseParticipant]
    let currencyCode: String
    let onEdit: (() -> Void)?

    private var receipt: TripPlannerReceiptDisplay {
        expense.receiptDisplay(snapshot: currencyPreferenceStore.exchangeRateSnapshot)
    }

    var body: some View {
        Group {
            if let onEdit {
                Button {
                    onEdit()
                } label: {
                    rowContent(showsChevron: true)
                }
                .buttonStyle(.plain)
            } else {
                rowContent(showsChevron: false)
            }
        }
    }

    @ViewBuilder
    private func rowContent(showsChevron: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(expense.categoryDisplayTitle)
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(expense.categoryTintColor)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(expense.categoryBackgroundTint))

                        HStack(spacing: 3) {
                            if receipt.kind == .estimated {
                                Text("≈").font(.caption.bold())
                            }
                            if let amount = receipt.amount {
                                AppCurrencyAmountLabel(
                                    amount: amount,
                                    currencyCode: receipt.currencyCode,
                                    font: .system(size: 15, weight: .black),
                                    fontSize: 15,
                                    color: .black,
                                    minimumFractionDigits: 2
                                )
                            } else {
                                Text("\(receipt.currencyCode) • amount unknown")
                                    .font(.caption.weight(.bold))
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }

                    Text(expense.title)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.black)
                        .lineLimit(1)

                    TripPlannerDetectedLinkList(text: expense.title)

                    Text(AppDateFormatting.dateString(from: expense.date, dateStyle: .medium))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.black.opacity(0.58))

                    HStack(spacing: 8) {
                        if let payer = participants.first(where: { $0.id == expense.paidById }) {
                            TripPlannerAvatarView(
                                name: payer.name,
                                username: payer.username ?? "",
                                avatarURL: payer.avatarURL,
                                size: 22
                            )

                            Text("Paid by \(payer.firstName)")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.black.opacity(0.74))
                        } else {
                            Text("Paid by \(expense.paidByName)")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.black.opacity(0.74))
                        }
                    }
                }

                Spacer()

                if showsChevron {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.black.opacity(0.38))
                        .padding(.top, 4)
                }
            }

            if receipt.kind == .estimated || receipt.kind == .amountUnavailable {
                Text("Original currency: \(receipt.currencyCode) • " + (receipt.kind == .estimated ? "Older receipt estimated" : "Exact receipt amount not saved"))
                    .font(.caption)
                    .foregroundStyle(.black.opacity(0.65))
                Text("Recorded: " + AppCurrencyFormatter.string(amount: expense.totalAmount, currencyCode: "USD", minimumFractionDigits: 2))
                    .font(.caption.weight(.semibold))
            } else if receipt.kind == .currencyUnknown {
                Text("Recorded USD value • Original currency not saved")
                    .font(.caption)
                    .foregroundStyle(.black.opacity(0.65))
            }
            if let charged = expense.chargedAmount, let code = expense.chargedCurrencyCode {
                Text("Charged: " + AppCurrencyFormatter.string(amount: charged, currencyCode: code, minimumFractionDigits: 2))
                    .font(.caption.bold())
            }
            if receipt.kind == .recorded && currencyCode != receipt.currencyCode && currencyCode != expense.chargedCurrencyCode {
                Text("Trip totals: " + TripPlannerCurrencyDisplay.stringFromUSD(expense.totalAmount,
                    currencyCode: currencyCode, snapshot: currencyPreferenceStore.tripExchangeRateSnapshot,
                    minimumFractionDigits: 2))
                    .font(.caption)
                    .foregroundStyle(.black.opacity(0.65))
            }
            if let payerShare = expense.payerShare {
                let share = expense.recordedShareDisplay(payerShare.amountOwed)
                Text(payerShare.participantName + " • own share: " +
                    AppCurrencyFormatter.string(amount: share.amount, currencyCode: share.currencyCode,
                                                minimumFractionDigits: 2) + " • Paid")
                    .font(.caption)
                    .foregroundStyle(Color(red: 0.12, green: 0.50, blue: 0.25))
            }

            if expense.isSettled {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(Color(red: 0.12, green: 0.50, blue: 0.25))

                    Text(String(localized: "trip_planner.expenses.settled_up"))
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Color(red: 0.12, green: 0.50, blue: 0.25))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    Capsule()
                        .fill(Color(red: 0.90, green: 0.97, blue: 0.90))
                )
            } else if expense.shares.isEmpty {
                Text("trip_planner.expenses.no_one_owes")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.black.opacity(0.56))
            } else {
                HStack(spacing: 8) {
                    Text("\(unpaidShares.count) open")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Color(red: 0.72, green: 0.18, blue: 0.18))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color.white.opacity(0.88)))

                    Text(unpaidSummary)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.black.opacity(0.66))
                        .lineLimit(1)
                }
            }

            if expense.linkedChecklistItemId != nil {
                Label(String(localized: "trip_planner.expenses.linked_checklist"), systemImage: "arrow.triangle.branch")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.black.opacity(0.62))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(expense.isSettled ? Color(red: 0.95, green: 0.99, blue: 0.95) : Color.white.opacity(0.78))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(expense.isSettled ? Color(red: 0.12, green: 0.50, blue: 0.25).opacity(0.16) : Color.clear, lineWidth: 1)
        )
    }

    private var unpaidShares: [TripPlannerExpenseShare] {
        expense.shares.filter { !$0.isPaid && $0.participantId != expense.paidById }
    }

    private var unpaidSummary: String {
        let names = unpaidShares.prefix(2).map { share in
            share.participantName.split(separator: " ").first.map(String.init) ?? share.participantName
        }
        if unpaidShares.isEmpty {
            return String(localized: "trip_planner.expenses.settled_up")
        }
        if unpaidShares.count > 2 {
            return "\(names.joined(separator: ", ")) +\(unpaidShares.count - 2) more"
        }
        return names.joined(separator: ", ")
    }

}

private struct TripPlannerExpenseInlineParticipantBadge: View {
    let participant: TripPlannerExpenseParticipant

    var body: some View {
        HStack(spacing: 8) {
            TripPlannerAvatarView(
                name: participant.name,
                username: participant.username ?? "",
                avatarURL: participant.avatarURL,
                size: 28
            )

            Text(participant.firstName)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.black)

            Image(systemName: "chevron.down")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.black.opacity(0.48))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            Capsule()
                .fill(Color.white.opacity(0.84))
        )
    }
}

private struct TripPlannerExpenseCategoryBreakdown: Identifiable {
    let title: String
    let tintColor: Color
    let amount: Double
    let percentage: Double

    var id: String { title }
}

private struct TripPlannerExpenseCategoryBreakdownView: View {
    @EnvironmentObject private var currencyPreferenceStore: CurrencyPreferenceStore

    let breakdown: [TripPlannerExpenseCategoryBreakdown]
    let totalSpent: Double
    let currencyCode: String

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            GeometryReader { geometry in
                HStack(spacing: 0) {
                    ForEach(Array(breakdown.enumerated()), id: \.element.id) { index, item in
                        item.tintColor
                            .frame(
                                width: segmentWidth(
                                    for: item,
                                    totalWidth: geometry.size.width,
                                    index: index,
                                    count: breakdown.count
                                )
                            )
                    }
                }
            }
            .frame(height: 14)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .stroke(Color.black.opacity(0.08), lineWidth: 1)
            )

            VStack(spacing: 10) {
                ForEach(breakdown) { item in
                    HStack(spacing: 10) {
                        Circle()
                            .fill(item.tintColor)
                            .frame(width: 8, height: 8)

                        Text(item.title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.black)

                        Spacer()

                        Text(percentText(item.percentage))
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(item.tintColor)

                        AppCurrencyAmountLabel(
                            amount: TripPlannerCurrencyDisplay.amountFromUSD(
                                item.amount,
                                currencyCode: currencyCode,
                                snapshot: currencyPreferenceStore.tripExchangeRateSnapshot
                            ),
                            currencyCode: currencyCode,
                            font: .system(size: 12, weight: .semibold),
                            fontSize: 12,
                            color: .black.opacity(0.58),
                            minimumFractionDigits: 2
                        )
                    }
                }
            }

            HStack(spacing: 4) {
                Text("trip_planner.expenses.total_tracked")
                AppCurrencyAmountLabel(
                    amount: TripPlannerCurrencyDisplay.amountFromUSD(
                        totalSpent,
                        currencyCode: currencyCode,
                        snapshot: currencyPreferenceStore.tripExchangeRateSnapshot
                    ),
                    currencyCode: currencyCode,
                    font: .system(size: 12, weight: .semibold),
                    fontSize: 12,
                    color: .black.opacity(0.56),
                    minimumFractionDigits: 2
                )
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.black.opacity(0.56))
        }
    }

    private func percentText(_ value: Double) -> String {
        "\(Int((value * 100).rounded()))%"
    }

    private func segmentWidth(
        for item: TripPlannerExpenseCategoryBreakdown,
        totalWidth: CGFloat,
        index: Int,
        count: Int
    ) -> CGFloat {
        if index == count - 1 {
            let used = breakdown.prefix(index).reduce(CGFloat.zero) { partial, item in
                partial + max(6, totalWidth * item.percentage)
            }
            return max(6, totalWidth - used)
        }
        return max(6, totalWidth * item.percentage)
    }

}

private struct TripPlannerCustomExpenseCategoryPrompt: View {
    let initialValue: String
    let onCancel: () -> Void
    let onSave: (String) -> Void

    @State private var name: String

    init(
        initialValue: String,
        onCancel: @escaping () -> Void,
        onSave: @escaping (String) -> Void
    ) {
        self.initialValue = initialValue
        self.onCancel = onCancel
        self.onSave = onSave
        _name = State(initialValue: initialValue)
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.22)
                .ignoresSafeArea()
                .onTapGesture {
                    onCancel()
                }

            VStack(alignment: .leading, spacing: 14) {
                Text("trip_planner.expenses.custom_category_title")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.black)

                TextField(String(localized: "trip_planner.expenses.custom_category_placeholder"), text: $name)
                    .textInputAutocapitalization(.words)
                    .font(.system(size: 15, weight: .semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.white.opacity(0.9))
                    )

                HStack(spacing: 10) {
                    Button(String(localized: "common.cancel")) {
                        onCancel()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.black.opacity(0.65))

                    Spacer()

                    Button(String(localized: "common.save")) {
                        onSave(trimmedName)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.black)
                    .opacity(trimmedName.isEmpty ? 0.4 : 1)
                    .disabled(trimmedName.isEmpty)
                }
            }
            .padding(18)
            .frame(maxWidth: 320)
            .background(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(Color(red: 0.98, green: 0.95, blue: 0.88).opacity(0.98))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .stroke(Color.white.opacity(0.65), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.18), radius: 24, y: 10)
            .padding(.horizontal, 24)
        }
    }
}

private struct TripPlannerExpenseTitlePrompt: View {
    let initialValue: String
    let onCancel: () -> Void
    let onSave: (String) -> Void

    @State private var title: String

    init(
        initialValue: String,
        onCancel: @escaping () -> Void,
        onSave: @escaping (String) -> Void
    ) {
        self.initialValue = initialValue
        self.onCancel = onCancel
        self.onSave = onSave
        _title = State(initialValue: initialValue)
    }

    private var trimmedTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.22)
                .ignoresSafeArea()
                .onTapGesture {
                    onCancel()
                }

            VStack(alignment: .leading, spacing: 14) {
                Text("trip_planner.expenses.expense_title")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.black)

                TextField(String(localized: "trip_planner.expenses.expense_title_placeholder"), text: $title)
                    .textInputAutocapitalization(.words)
                    .font(.system(size: 15, weight: .semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.white.opacity(0.9))
                    )

                HStack(spacing: 10) {
                    Button(String(localized: "common.cancel")) {
                        onCancel()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.black.opacity(0.65))

                    Spacer()

                    Button(String(localized: "common.save")) {
                        onSave(trimmedTitle)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.black)
                    .opacity(trimmedTitle.isEmpty ? 0.4 : 1)
                    .disabled(trimmedTitle.isEmpty)
                }
            }
            .padding(18)
            .frame(maxWidth: 320)
            .background(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(Color(red: 0.98, green: 0.95, blue: 0.88).opacity(0.98))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .stroke(Color.white.opacity(0.65), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.18), radius: 24, y: 10)
            .padding(.horizontal, 24)
        }
    }
}

private struct TripPlannerExpenseDeleteConfirmationPrompt: View {
    let onCancel: () -> Void
    let onDelete: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.16)
                .ignoresSafeArea()
                .onTapGesture {
                    onCancel()
                }

            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("trip_planner.expenses.delete_title")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(.black)

                    Text("trip_planner.expenses.delete_message")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.black.opacity(0.66))
                }

                HStack(spacing: 10) {
                    Button(String(localized: "common.cancel")) {
                        onCancel()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.black.opacity(0.65))

                    Spacer()

                    Button(String(localized: "trip_planner.expenses.delete")) {
                        onDelete()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(Color(red: 0.72, green: 0.18, blue: 0.18))
                }
            }
            .padding(18)
            .frame(maxWidth: 320)
            .background(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(Color(red: 0.98, green: 0.95, blue: 0.88).opacity(0.98))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .stroke(Color.white.opacity(0.65), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.18), radius: 24, y: 10)
            .padding(.horizontal, 24)
        }
    }
}

private struct TripPlannerExpenseParticipantGrid: View {
    let participants: [TripPlannerExpenseParticipant]
    let selectedIDs: Set<String>
    let onToggle: (String) -> Void

    private let columns = [
        GridItem(.flexible(), spacing: 8),
        GridItem(.flexible(), spacing: 8)
    ]

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
            ForEach(participants) { participant in
                Button {
                    onToggle(participant.id)
                } label: {
                    HStack(spacing: 8) {
                        TripPlannerAvatarView(
                            name: participant.name,
                            username: participant.username ?? "",
                            avatarURL: participant.avatarURL,
                            size: 26
                        )

                        Text(participant.firstName)
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.black)
                            .lineLimit(1)

                        Spacer(minLength: 0)

                        if selectedIDs.contains(participant.id) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 15, weight: .bold))
                                .foregroundStyle(.black)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.white.opacity(selectedIDs.contains(participant.id) ? 0.95 : 0.78))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(selectedIDs.contains(participant.id) ? Color.black.opacity(0.22) : Color.clear, lineWidth: 1.4)
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }
}

private struct TripPlannerExpenseShareEditorRow: View {
    let share: TripPlannerExpenseShare
    let currencyCode: String
    let isPayer: Bool
    let participant: TripPlannerExpenseParticipant?
    let onUpdate: (Bool) -> Void

    var body: some View {
        HStack(spacing: 12) {
            if let participant {
                TripPlannerAvatarView(
                    name: participant.name,
                    username: participant.username ?? "",
                    avatarURL: participant.avatarURL,
                    size: 34
                )
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(participant?.firstName ?? share.participantName)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(share.isPaid ? Color(red: 0.14, green: 0.47, blue: 0.25) : .black)

                AppCurrencyAmountLabel(
                    amount: share.amountOwed,
                    currencyCode: currencyCode,
                    font: .system(size: 13, weight: .semibold),
                    fontSize: 13,
                    color: share.isPaid ? Color(red: 0.14, green: 0.47, blue: 0.25).opacity(0.78) : .black.opacity(0.64),
                    minimumFractionDigits: 2
                )
            }

            Spacer()

            if isPayer {
                Label("Paid • own share", systemImage: "checkmark.circle.fill")
                    .font(.caption.bold())
                    .foregroundStyle(.green)
            } else {
                TripPlannerExpensePaidStatusControl(isPaid: share.isPaid, onChange: onUpdate)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(share.isPaid ? Color(red: 0.90, green: 0.97, blue: 0.90) : Color.white.opacity(0.74))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(share.isPaid ? Color(red: 0.12, green: 0.50, blue: 0.25).opacity(0.18) : Color.clear, lineWidth: 1)
        )
    }

}

private struct TripPlannerExpensePaidStatusControl: View {
    let isPaid: Bool
    let onChange: (Bool) -> Void

    var body: some View {
        GeometryReader { geometry in
            let inset: CGFloat = 3
            let thumbWidth = max((geometry.size.width - (inset * 2)) / 2, 0)

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.black.opacity(0.045))

                Capsule()
                    .fill(isPaid ? Color(red: 0.84, green: 0.95, blue: 0.88) : Color.white.opacity(0.96))
                    .overlay(
                        Capsule()
                            .stroke(isPaid ? Color(red: 0.25, green: 0.63, blue: 0.40).opacity(0.16) : Color.black.opacity(0.05), lineWidth: 0.8)
                    )
                    .shadow(color: .black.opacity(0.08), radius: 8, y: 2)
                    .frame(width: thumbWidth, height: geometry.size.height - (inset * 2))
                    .offset(x: isPaid ? thumbWidth : 0)
                    .padding(inset)

                HStack(spacing: 0) {
                    optionButton(
                        title: String(localized: "trip_planner.expenses.not_paid"),
                        isActive: !isPaid,
                        activeColor: Color(red: 0.63, green: 0.18, blue: 0.18),
                        action: { onChange(false) }
                    )

                    optionButton(
                        title: String(localized: "trip_planner.expenses.paid"),
                        isActive: isPaid,
                        activeColor: Color(red: 0.17, green: 0.52, blue: 0.28),
                        action: { onChange(true) }
                    )
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .frame(width: 152, height: 38)
        .overlay(
            Capsule()
                .stroke(Color.white.opacity(0.58), lineWidth: 0.8)
        )
        .animation(.interactiveSpring(response: 0.28, dampingFraction: 0.82, blendDuration: 0.14), value: isPaid)
    }

    private func optionButton(
        title: String,
        isActive: Bool,
        activeColor: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundStyle(isActive ? activeColor : .black.opacity(0.46))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private extension TripPlannerExpense {
    func withSettlement(for shareIDs: Set<UUID>, paid: Bool) -> TripPlannerExpense {
        let updated = shares.map { share in
            guard share.participantId != paidById, shareIDs.contains(share.id), share.isPaid != paid else { return share }
            return TripPlannerExpenseShare(id: share.id, participantId: share.participantId,
                participantName: share.participantName, participantUsername: share.participantUsername,
                amountOwed: share.amountOwed, isPaid: paid, paymentMethod: paid ? .manual : nil)
        }
        return TripPlannerExpense(id: id, linkedChecklistItemId: linkedChecklistItemId, category: category,
            customCategoryName: customCategoryName, entryCurrencyCode: entryCurrencyCode,
            originalAmount: originalAmount, chargedAmount: chargedAmount, chargedCurrencyCode: chargedCurrencyCode,
            ledgerExchangeRate: ledgerExchangeRate, ledgerExchangeRateSource: ledgerExchangeRateSource,
            title: title, totalAmount: totalAmount, paidById: paidById, paidByName: paidByName,
            paidByUsername: paidByUsername, splitMode: splitMode, date: date,
            participantIds: participantIds, participantNames: participantNames, shares: updated)
    }

    var payerShare: TripPlannerExpenseShare? {
        guard participantIds.contains(paidById) else { return nil }
        if let existing = shares.first(where: { $0.participantId == paidById }) { return existing }
        return TripPlannerExpenseShare(participantId: paidById, participantName: paidByName,
                                       participantUsername: paidByUsername,
                                       amountOwed: max(0, totalAmount - shares.reduce(0) { $0 + $1.amountOwed }),
                                       isPaid: true, paymentMethod: .manual)
    }
    var isSettled: Bool {
        shares.allSatisfy { $0.isPaid || $0.participantId == paidById }
    }

    func matchesChecklistItem(
        _ item: TripPlannerChecklistItem,
        date: Date,
        amount: Double?
    ) -> Bool {
        guard category == item.category.defaultExpenseCategory else { return false }
        guard Self.normalizedMatchingTitle(title) == Self.normalizedMatchingTitle(item.title) else { return false }
        guard Calendar.current.isDate(self.date, inSameDayAs: date) else { return false }

        if let amount {
            guard abs(totalAmount - amount) < 0.01 else { return false }
        }

        return true
    }

    private static func normalizedMatchingTitle(_ title: String) -> String {
        title
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: AppDisplayLocale.current)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .lowercased()
    }

    var categoryDisplayTitle: String {
        let trimmedCustom = customCategoryName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if category == .other, !trimmedCustom.isEmpty {
            return trimmedCustom
        }
        return category.title
    }

    var categoryTintColor: Color {
        if category == .other,
           let customCategoryName,
           !customCategoryName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return Self.customCategoryColor(for: customCategoryName)
        }
        return category.tintColor
    }

    var categoryBackgroundTint: Color {
        categoryTintColor.opacity(0.14)
    }

    private static func customCategoryColor(for name: String) -> Color {
        let palette: [Color] = [
            Color(red: 0.20, green: 0.47, blue: 0.62),
            Color(red: 0.22, green: 0.54, blue: 0.38),
            Color(red: 0.78, green: 0.36, blue: 0.24),
            Color(red: 0.71, green: 0.45, blue: 0.22),
            Color(red: 0.54, green: 0.33, blue: 0.64),
            Color(red: 0.76, green: 0.30, blue: 0.46),
            Color(red: 0.28, green: 0.57, blue: 0.56),
            Color(red: 0.55, green: 0.41, blue: 0.25)
        ]

        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let scalarTotal = normalized.unicodeScalars.reduce(0) { partialResult, scalar in
            partialResult + Int(scalar.value)
        }

        return palette[abs(scalarTotal) % palette.count]
    }
}

private extension TripPlannerTrip {
    var countryChipItems: [(id: String, title: String)] {
        countryIds.map { id in
            (id: id, title: "\(id.flagEmoji) \(CountrySelectionFormatter.localizedName(for: id))")
        }
    }

    var effectivePlannerCurrencyCode: String {
        plannerCurrencyCode ?? CurrencyPreferenceStore.persistedDefaultCurrencyCode()
    }

    var availabilityParticipants: [TripPlannerAvailabilityParticipant] {
        availabilityParticipants(currentUserId: SupabaseManager.shared.currentUserId)
    }

    func availabilityParticipants(currentUserId: UUID?) -> [TripPlannerAvailabilityParticipant] {
        var ordered: [TripPlannerAvailabilityParticipant] = []
        var seen = Set<String>()
        let profileService = ProfileService(supabase: SupabaseManager.shared)

        func append(snapshot: TripPlannerFriendSnapshot, preferCurrentUserName: Bool = false) {
            let id = snapshot.id.uuidString
            guard seen.insert(id).inserted else { return }

            if preferCurrentUserName,
               let currentUserId,
               snapshot.id == currentUserId,
               let cachedProfile = profileService.memoryCachedProfile(userId: currentUserId) {
                ordered.append(
                    TripPlannerAvailabilityParticipant(
                        id: id,
                        name: cachedProfile.tripDisplayName,
                        username: cachedProfile.username,
                        avatarURL: cachedProfile.avatarUrl
                    )
                )
            } else {
                ordered.append(
                    TripPlannerAvailabilityParticipant(
                        id: id,
                        name: snapshot.displayName,
                        username: snapshot.username,
                        avatarURL: snapshot.avatarURL
                    )
                )
            }
        }

        func append(userId: UUID, fallbackName: String? = nil, preferCurrentUserName: Bool = false) {
            if let existing = friends.first(where: { $0.id == userId }) {
                append(snapshot: existing, preferCurrentUserName: preferCurrentUserName)
            } else if let ownerSnapshot = effectiveOwnerSnapshot, ownerSnapshot.id == userId {
                append(snapshot: ownerSnapshot, preferCurrentUserName: preferCurrentUserName)
            } else if let cachedProfile = profileService.memoryCachedProfile(userId: userId) {
                append(
                    snapshot: TripPlannerFriendSnapshot(
                        id: cachedProfile.id,
                        displayName: cachedProfile.tripDisplayName,
                        username: cachedProfile.username,
                        avatarURL: cachedProfile.avatarUrl
                    ),
                    preferCurrentUserName: preferCurrentUserName
                )
            } else {
                append(
                    snapshot: TripPlannerFriendSnapshot(
                        id: userId,
                        displayName: fallbackName ?? "Traveler",
                        username: "traveler",
                        avatarURL: nil
                    ),
                    preferCurrentUserName: preferCurrentUserName
                )
            }
        }

        if let ownerId {
            append(userId: ownerId, fallbackName: "Owner", preferCurrentUserName: ownerId == currentUserId)
        } else if let currentUserId {
            append(userId: currentUserId, fallbackName: String(localized: "trip_planner.you"), preferCurrentUserName: true)
        } else {
            ordered.append(.you)
            seen.insert(TripPlannerAvailabilityParticipant.you.id)
        }

        for friend in friends {
            append(snapshot: friend, preferCurrentUserName: friend.id == currentUserId)
        }

        if let currentUserId {
            append(userId: currentUserId, fallbackName: String(localized: "trip_planner.you"), preferCurrentUserName: true)
        }

        return ordered
    }

    func normalizedAvailabilityProposals(currentUserId: UUID?) -> [TripPlannerAvailabilityProposal] {
        let legacySelfId = ownerId ?? currentUserId
        let participantsByID = Dictionary(uniqueKeysWithValues: availabilityParticipants(currentUserId: currentUserId).map { ($0.id, $0) })

        return availability.map { proposal in
            guard proposal.participantId == "self",
                  let legacySelfId else {
                return proposal
            }

            let normalizedID = legacySelfId.uuidString
            let participant = participantsByID[normalizedID]
            return TripPlannerAvailabilityProposal(
                id: proposal.id,
                participantId: normalizedID,
                participantName: participant?.name ?? proposal.participantName,
                participantUsername: participant?.username ?? proposal.participantUsername,
                participantAvatarURL: participant?.avatarURL ?? proposal.participantAvatarURL,
                kind: proposal.kind,
                startDate: proposal.startDate,
                endDate: proposal.endDate
            )
        }
    }
}

private struct TripPlannerAvailabilityParticipant: Identifiable, Hashable {
    let id: String
    let name: String
    let username: String?
    let avatarURL: String?

    static let you = TripPlannerAvailabilityParticipant(
        id: "self",
        name: String(localized: "trip_planner.you"),
        username: nil,
        avatarURL: nil
    )
}

private enum TripPlannerCurrencyDisplay {
    static func amountFromUSD(
        _ amount: Double,
        currencyCode: String,
        snapshot: ExchangeRateSnapshot?
    ) -> Double {
        CurrencyConversion.convert(
            amount,
            from: "USD",
            to: currencyCode,
            snapshot: snapshot
        ) ?? amount
    }

    static func amountToUSD(
        _ amount: Double,
        currencyCode: String,
        snapshot: ExchangeRateSnapshot?
    ) -> Double {
        CurrencyConversion.convert(
            amount,
            from: currencyCode,
            to: "USD",
            snapshot: snapshot
        ) ?? amount
    }

    static func stringFromUSD(
        _ amount: Double,
        currencyCode: String,
        snapshot: ExchangeRateSnapshot?,
        maximumFractionDigits: Int = 2,
        minimumFractionDigits: Int = 0
    ) -> String {
        let converted = amountFromUSD(amount, currencyCode: currencyCode, snapshot: snapshot)
        return AppCurrencyFormatter.string(
            amount: converted,
            currencyCode: currencyCode,
            maximumFractionDigits: maximumFractionDigits,
            minimumFractionDigits: minimumFractionDigits
        )
    }

    static func editableTextFromUSD(
        _ amount: Double,
        currencyCode: String,
        snapshot: ExchangeRateSnapshot?
    ) -> String {
        let converted = amountFromUSD(amount, currencyCode: currencyCode, snapshot: snapshot)
        return AppCurrencyFormatter.editableText(amount: converted, currencyCode: currencyCode, locale: .current)
    }
}

private struct TripPlannerAvailabilityOverlap: Identifiable {
    let id = UUID()
    let startDate: Date
    let endDate: Date
    let exactParticipantCount: Int
    let totalParticipantCount: Int

    var isFullMatch: Bool {
        exactParticipantCount == totalParticipantCount
    }
}

private struct TripPlannerStatsPreviewSection: View {
    @EnvironmentObject private var currencyPreferenceStore: CurrencyPreferenceStore

    let countries: [Country]
    let startDate: Date?
    let endDate: Date?
    let tripDayPlans: [TripPlannerDayPlan]
    let weights: ScoreWeights
    let preferredMonth: Int
    let isGroupTrip: Bool
    let travelerCount: Int
    let currencyCode: String
    let groupVisaNeeds: [TripPlannerTravelerVisaNeed]

    private var selectedMonth: Int {
        guard let startDate else { return preferredMonth }
        return Calendar.current.component(.month, from: startDate)
    }

    private var effectiveWeights: ScoreWeights {
        isGroupTrip ? .default : weights
    }

    private var countryByID: [String: Country] {
        Dictionary(uniqueKeysWithValues: countries.map { ($0.id, $0) })
    }

    private var normalizedDayPlans: [TripPlannerDayPlan] {
        TripPlannerDayPlanBuilder.syncedDayPlans(
            existingPlans: tripDayPlans,
            startDate: startDate,
            endDate: endDate,
            countries: countries.map { ($0.id, $0.name) }
        )
    }

    private var weightedCountryDays: [Country] {
        normalizedDayPlans.compactMap { plan in
            guard plan.kind == .country, let countryId = plan.countryId else { return nil }
            return countryByID[countryId]
        }
    }

    private var tripScore: Int? {
        let values = countries.map {
            $0.applyingOverallScore(using: effectiveWeights, selectedMonth: selectedMonth).score
        }
        .compactMap { $0 }

        guard !values.isEmpty else { return nil }
        return Int((Double(values.reduce(0, +)) / Double(values.count)).rounded())
    }

    private var tripLengthDays: Int? {
        guard let startDate, let endDate else { return nil }
        let days = Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: startDate), to: Calendar.current.startOfDay(for: endDate)).day ?? 0
        return max(days + 1, 1)
    }

    private var estimatedTripCostPerPerson: Int? {
        let weightedSpend = weightedCountryDays.compactMap(estimatedDailySpendPerTraveler)
        if !weightedSpend.isEmpty {
            return Int(weightedSpend.reduce(0, +).rounded())
        }

        let fallbackSpend = countries.compactMap(estimatedDailySpendPerTraveler)
        guard
            !fallbackSpend.isEmpty,
            let tripLengthDays
        else {
            return nil
        }

        let average = fallbackSpend.reduce(0, +) / Double(fallbackSpend.count)
        return Int((average * Double(tripLengthDays)).rounded())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("trip_planner.stats.overall_score")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.black.opacity(0.62))

                    if let tripScore {
                        ScorePill(score: tripScore)
                            .fixedSize(horizontal: true, vertical: true)
                    } else {
                        Text("trip_planner.stats.na")
                            .font(.system(size: 26, weight: .bold))
                            .foregroundStyle(.black)
                    }

                    if !summaryText.isEmpty {
                        Text(summaryText)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.black.opacity(0.68))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: 0)

                VStack(alignment: .trailing, spacing: 6) {
                    costTextView

                    Text(isGroupTrip ? String(localized: "trip_planner.stats.hotel_share_group") : String(localized: "trip_planner.stats.per_person_estimate"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.black.opacity(0.56))
                        .multilineTextAlignment(.trailing)
                }
            }

        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color.white.opacity(0.8))
        )
    }

    private var summaryText: String {
        return ""
    }

    @ViewBuilder
    private var costTextView: some View {
        if let estimatedTripCostPerPerson {
            AppCurrencyAmountLabel(
                amount: TripPlannerCurrencyDisplay.amountFromUSD(
                    Double(estimatedTripCostPerPerson),
                    currencyCode: currencyCode,
                    snapshot: currencyPreferenceStore.tripExchangeRateSnapshot
                ),
                currencyCode: currencyCode,
                font: .system(size: 18, weight: .bold),
                fontSize: 18,
                color: .black,
                maximumFractionDigits: 2,
                minimumFractionDigits: 2
            )
        } else {
            Text("trip_planner.stats.add_dates")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(.black)
                .multilineTextAlignment(.trailing)
        }
    }

    private func estimatedDailySpendPerTraveler(for country: Country) -> Double? {
        let hotel = country.dailySpendHotelUsd ?? 0
        let food = country.dailySpendFoodUsd ?? 0
        let activities = country.dailySpendActivitiesUsd ?? 0
        let total = country.dailySpendTotalUsd
        let uncategorized = max((total ?? 0) - hotel - food - activities, 0)

        if isGroupTrip, travelerCount > 1 {
            let groupAdjusted = (hotel / Double(travelerCount)) + food + activities + uncategorized
            if groupAdjusted > 0 {
                return groupAdjusted
            }
        }

        if let total, total > 0 {
            return total
        }

        let componentTotal = hotel + food + activities
        return componentTotal > 0 ? componentTotal : nil
    }
}

private struct TripPlannerTripScoreBreakdownView: View {
    let countries: [Country]
    let startDate: Date?
    let endDate: Date?
    let tripDayPlans: [TripPlannerDayPlan]
    let weights: ScoreWeights
    let preferredMonth: Int
    let isGroupTrip: Bool
    let travelerCount: Int
    let currencyCode: String
    let passportLabel: String
    let groupLanguageScoresByCountry: [String: Int]
    let groupVisaNeeds: [TripPlannerTravelerVisaNeed]

    var body: some View {
        ZStack {
            Theme.pageBackground("travel2")
                .ignoresSafeArea()

            VStack(spacing: 0) {
                Theme.titleBanner(String(localized: "trip_planner.stats.trip_score_title"))

                ScrollView {
                    VStack(spacing: 18) {
                        if isGroupTrip {
                            TripPlannerInfoCard(
                                text: String(localized: "trip_planner.stats.group_score_hint"),
                                systemImage: "person.3.sequence.fill"
                            )
                        }

                            TripPlannerStatsSection(
                                countries: countries,
                                startDate: startDate,
                                endDate: endDate,
                                tripDayPlans: tripDayPlans,
                                weights: weights,
                                preferredMonth: preferredMonth,
                                isGroupTrip: isGroupTrip,
                                travelerCount: travelerCount,
                                currencyCode: currencyCode,
                                passportLabel: passportLabel,
                                groupLanguageScoresByCountry: groupLanguageScoresByCountry,
                                groupVisaNeeds: groupVisaNeeds
                        )
                    }
                    .padding(.horizontal, Theme.pageHorizontalInset)
                    .padding(.top, 18)
                    .padding(.bottom, 32)
                }
                .scrollIndicators(.hidden)
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct TripPlannerStatsSection: View {
    @EnvironmentObject private var currencyPreferenceStore: CurrencyPreferenceStore

    let countries: [Country]
    let startDate: Date?
    let endDate: Date?
    let tripDayPlans: [TripPlannerDayPlan]
    let weights: ScoreWeights
    let preferredMonth: Int
    let isGroupTrip: Bool
    let travelerCount: Int
    let currencyCode: String
    let passportLabel: String
    let groupLanguageScoresByCountry: [String: Int]
    let groupVisaNeeds: [TripPlannerTravelerVisaNeed]
    @State private var isShowingEstimatedCostBreakdown = false

    private var selectedMonth: Int {
        guard let startDate else { return preferredMonth }
        return Calendar.current.component(.month, from: startDate)
    }

    private var effectiveWeights: ScoreWeights {
        isGroupTrip ? .default : weights
    }

    private var scoredCountries: [Country] {
        countries.map {
            $0.applyingOverallScore(using: effectiveWeights, selectedMonth: selectedMonth)
        }
    }

    private var affordabilityScores: [Int] {
        countries.compactMap(\.affordabilityScore)
    }

    private var dailySpendValues: [Double] {
        countries.compactMap(\.dailySpendTotalUsd)
    }

    private var countryByID: [String: Country] {
        Dictionary(uniqueKeysWithValues: countries.map { ($0.id, $0) })
    }

    private var normalizedDayPlans: [TripPlannerDayPlan] {
        TripPlannerDayPlanBuilder.syncedDayPlans(
            existingPlans: tripDayPlans,
            startDate: startDate,
            endDate: endDate,
            countries: countries.map { ($0.id, $0.name) }
        )
    }

    private var weightedCountryDays: [Country] {
        normalizedDayPlans.compactMap { plan in
            guard plan.kind == .country, let countryId = plan.countryId else { return nil }
            return countryByID[countryId]
        }
    }

    private var averageAffordability: Int? {
        guard !affordabilityScores.isEmpty else { return nil }
        return Int((Double(affordabilityScores.reduce(0, +)) / Double(affordabilityScores.count)).rounded())
    }

    private var averageDailySpend: Int? {
        let weightedSpend = weightedCountryDays.compactMap(estimatedDailySpendPerTraveler)
        if !weightedSpend.isEmpty {
            return Int((weightedSpend.reduce(0, +) / Double(weightedSpend.count)).rounded())
        }
        let fallbackSpend = countries.compactMap(estimatedDailySpendPerTraveler)
        guard !fallbackSpend.isEmpty else { return nil }
        return Int((fallbackSpend.reduce(0, +) / Double(fallbackSpend.count)).rounded())
    }

    private var tripLengthDays: Int? {
        guard let startDate, let endDate else { return nil }
        let days = Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: startDate), to: Calendar.current.startOfDay(for: endDate)).day ?? 0
        return max(days + 1, 1)
    }

    private var estimatedTripCostPerPerson: Int? {
        let breakdownTotal = estimatedCostBreakdown.reduce(0) { $0 + $1.amount }
        if breakdownTotal > 0.009 {
            return Int(breakdownTotal.rounded())
        }
        guard let averageDailySpend, let tripLengthDays else { return nil }
        return averageDailySpend * tripLengthDays
    }

    private var estimatedCostBreakdown: [TripPlannerCostBreakdownLine] {
        let itineraryBreakdown = itineraryCostBreakdown
        if !itineraryBreakdown.isEmpty {
            return itineraryBreakdown
        }

        guard let tripLengthDays, !countries.isEmpty else { return [] }

        let averageAccommodation = countries.compactMap(accommodationCostPerNight).averageOrZero * Double(tripLengthDays)
        let averageFood = countries.compactMap(\.dailySpendFoodUsd).averageOrZero * Double(tripLengthDays)
        let averageActivities = countries.compactMap(\.dailySpendActivitiesUsd).averageOrZero * Double(tripLengthDays)
        let averageOther = countries.compactMap(otherDailyCost).averageOrZero * Double(tripLengthDays)

        return [
            TripPlannerCostBreakdownLine(title: String(localized: "trip_planner.expenses.category.accommodation"), amount: averageAccommodation, detail: String(localized: "trip_planner.stats.cost_detail.nightly_stays")),
            TripPlannerCostBreakdownLine(title: String(localized: "trip_planner.expenses.category.food"), amount: averageFood, detail: String(localized: "trip_planner.stats.cost_detail.average_food")),
            TripPlannerCostBreakdownLine(title: String(localized: "trip_planner.expenses.category.activities"), amount: averageActivities, detail: String(localized: "trip_planner.stats.cost_detail.average_activities")),
            TripPlannerCostBreakdownLine(title: String(localized: "trip_planner.expenses.category.other"), amount: averageOther, detail: String(localized: "trip_planner.stats.cost_detail.other_daily"))
        ]
        .filter { $0.amount > 0.009 }
    }

    private var itineraryCostBreakdown: [TripPlannerCostBreakdownLine] {
        guard !normalizedDayPlans.isEmpty else { return [] }

        var accommodation = 0.0
        var food = 0.0
        var activities = 0.0
        var other = 0.0

        for index in normalizedDayPlans.indices {
            let plan = normalizedDayPlans[index]

            if let overnightCountry = overnightCountry(for: index) {
                accommodation += accommodationCostPerNight(for: overnightCountry)
            }

            if plan.kind == .country,
               let countryId = plan.countryId,
               let country = countryByID[countryId] {
                food += country.dailySpendFoodUsd ?? 0
                activities += country.dailySpendActivitiesUsd ?? 0
                other += otherDailyCost(for: country)
            }
        }

        return [
            TripPlannerCostBreakdownLine(title: String(localized: "trip_planner.expenses.category.accommodation"), amount: accommodation, detail: String(localized: "trip_planner.stats.cost_detail.arrival_night_stays")),
            TripPlannerCostBreakdownLine(title: String(localized: "trip_planner.expenses.category.food"), amount: food, detail: String(localized: "trip_planner.stats.cost_detail.country_days_only")),
            TripPlannerCostBreakdownLine(title: String(localized: "trip_planner.expenses.category.activities"), amount: activities, detail: String(localized: "trip_planner.stats.cost_detail.country_days_only")),
            TripPlannerCostBreakdownLine(title: String(localized: "trip_planner.expenses.category.other"), amount: other, detail: String(localized: "trip_planner.stats.cost_detail.local_transport_uncategorized"))
        ]
        .filter { $0.amount > 0.009 }
    }

    private var visaPrepCountries: [Country] {
        countries.filter {
            ["evisa", "visa_required", "entry_permit", "ban"].contains($0.visaType ?? "")
        }
    }

    private var easyEntryCountries: [Country] {
        countries.filter {
            ["own_passport", "freedom_of_movement", "visa_free", "voa"].contains($0.visaType ?? "")
        }
    }

    private var overstayRiskCountries: [Country] {
        guard let tripLengthDays else { return [] }
        return countries.filter { country in
            guard let allowedDays = country.visaAllowedDays else { return false }
            return tripLengthDays > allowedDays
        }
    }

    private var allCountriesVisaFreeForTrip: Bool {
        !countries.isEmpty && countries.allSatisfy { country in
            ["own_passport", "freedom_of_movement", "visa_free"].contains(country.visaType ?? "")
        } && overstayRiskCountries.isEmpty
    }

    private var allCountriesNeedNoAdvanceVisa: Bool {
        !countries.isEmpty && countries.allSatisfy { country in
            ["own_passport", "freedom_of_movement", "visa_free", "voa"].contains(country.visaType ?? "")
        } && overstayRiskCountries.isEmpty
    }

    private var averageOverallScore: Int? {
        average(of: scoredCountries.compactMap(\.score))
    }

    private var averageAdvisoryScore: Int? {
        average(of: countries.compactMap(\.advisoryScore))
    }

    private var averageSeasonalityScore: Int? {
        average(of: countries.compactMap { $0.resolvedSeasonalityScore(for: selectedMonth) })
    }

    private var categoryAverages: [TripPlannerScoreAverage] {
        [
            TripPlannerScoreAverage(title: String(localized: "trip_planner.stats.category.overall"), subtitle: String(localized: "trip_planner.stats.category.overall_subtitle"), score: averageOverallScore),
            TripPlannerScoreAverage(title: String(localized: "trip_planner.stats.category.advisory"), subtitle: String(localized: "trip_planner.stats.category.advisory_subtitle"), score: averageAdvisoryScore),
            TripPlannerScoreAverage(title: String(localized: "trip_planner.stats.category.seasonality"), subtitle: monthSummaryText, score: averageSeasonalityScore),
            TripPlannerScoreAverage(title: String(localized: "trip_planner.stats.category.visa"), subtitle: String(localized: "trip_planner.stats.category.visa_subtitle"), score: average(of: countries.compactMap(\.visaEaseScore))),
            TripPlannerScoreAverage(title: String(localized: "trip_planner.stats.category.budget"), subtitle: String(localized: "trip_planner.stats.category.budget_subtitle"), score: averageAffordability),
            TripPlannerScoreAverage(title: String(localized: "trip_planner.stats.category.language"), subtitle: isGroupTrip ? String(localized: "trip_planner.stats.category.language_group_subtitle") : String(localized: "trip_planner.stats.category.language_solo_subtitle"), score: averageLanguageScore)
        ]
    }

    private var averageLanguageScore: Int? {
        let values = countries.compactMap { groupLanguageScoresByCountry[$0.id] }
        return average(of: values)
    }

    private var affectedTravelerCount: Int {
        Set(groupVisaNeeds.map(\.travelerId)).count
    }

    private var visibleVisaSummaries: [TripPlannerVisaSummary] {
        Array(visaSummaries.prefix(3))
    }

    private var hiddenVisaSummaryCount: Int {
        max(visaSummaries.count - visibleVisaSummaries.count, 0)
    }

    private var visaSummaries: [TripPlannerVisaSummary] {
        if isGroupTrip {
            var grouped: [String: TripPlannerVisaSummary] = [:]

            for need in groupVisaNeeds {
                if var existing = grouped[need.countryID] {
                    existing.add(need)
                    grouped[need.countryID] = existing
                } else {
                    grouped[need.countryID] = TripPlannerVisaSummary(need: need)
                }
            }

            return grouped.values.sorted { lhs, rhs in
                if lhs.exceedsAllowedStay != rhs.exceedsAllowedStay {
                    return lhs.exceedsAllowedStay && !rhs.exceedsAllowedStay
                }
                if lhs.travelerCount != rhs.travelerCount {
                    return lhs.travelerCount > rhs.travelerCount
                }
                return lhs.countryName.localizedCaseInsensitiveCompare(rhs.countryName) == .orderedAscending
            }
        }

        let riskByCountry = Dictionary(uniqueKeysWithValues: overstayRiskCountries.map { ($0.id, $0) })
        let prepOnlyCountries = visaPrepCountries.filter { riskByCountry[$0.id] == nil }
        let combined = overstayRiskCountries + prepOnlyCountries

        return combined.map { country in
            TripPlannerVisaSummary(
                countryID: country.id,
                countryName: country.name,
                countryFlag: country.flagEmoji,
                passportLabels: [country.visaPassportLabel ?? passportLabel],
                travelerNames: [],
                travelerCount: 0,
                allowedDays: country.visaAllowedDays,
                exceedsAllowedStay: overstayRiskCountries.contains(where: { $0.id == country.id }),
                visaType: country.visaType
            )
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !categoryAverages.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("trip_planner.stats.score_breakdown")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.black)

                    LazyVGrid(
                        columns: [
                            GridItem(.flexible(), spacing: 10, alignment: .top),
                            GridItem(.flexible(), spacing: 10, alignment: .top)
                        ],
                        spacing: 10
                    ) {
                        ForEach(categoryAverages) { metric in
                            TripPlannerCategoryAverageCard(metric: metric)
                        }
                    }
                }
                .padding(16)
                .background(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(Color.white.opacity(0.92))
                )
            }

            HStack(spacing: 10) {
                TripPlannerStatPill(
                    title: String(localized: "trip_planner.stats.estimated_total_per_person"),
                    detail: estimatedCostDetail,
                    accessorySystemImage: estimatedCostBreakdown.isEmpty ? nil : (isShowingEstimatedCostBreakdown ? "chevron.up" : "chevron.down"),
                    action: estimatedCostBreakdown.isEmpty ? nil : {
                        isShowingEstimatedCostBreakdown.toggle()
                    }
                ) {
                    if let estimatedTripCostPerPerson {
                        AppCurrencyAmountLabel(
                            amount: TripPlannerCurrencyDisplay.amountFromUSD(
                                Double(estimatedTripCostPerPerson),
                                currencyCode: currencyCode,
                                snapshot: currencyPreferenceStore.tripExchangeRateSnapshot
                            ),
                            currencyCode: currencyCode,
                            font: .system(size: 21, weight: .bold),
                            fontSize: 21,
                            color: .black,
                            maximumFractionDigits: 2,
                            minimumFractionDigits: 2
                        )
                    } else {
                        Text(String(localized: "trip_planner.stats.add_trip_dates"))
                            .font(.system(size: 21, weight: .bold))
                            .foregroundStyle(.black)
                    }
                }

                TripPlannerStatPill(
                    title: String(localized: "trip_planner.stats.typical_daily_spend"),
                    detail: dailySpendDetail
                ) {
                    if let averageDailySpend {
                        AppCurrencyAmountLabel(
                            amount: TripPlannerCurrencyDisplay.amountFromUSD(
                                Double(averageDailySpend),
                                currencyCode: currencyCode,
                                snapshot: currencyPreferenceStore.tripExchangeRateSnapshot
                            ),
                            currencyCode: currencyCode,
                            font: .system(size: 21, weight: .bold),
                            fontSize: 21,
                            color: .black,
                            maximumFractionDigits: 2,
                            minimumFractionDigits: 2
                        )
                    } else {
                        Text(String(localized: "trip_planner.stats.na"))
                            .font(.system(size: 21, weight: .bold))
                            .foregroundStyle(.black)
                    }
                }
            }

            if isShowingEstimatedCostBreakdown, !estimatedCostBreakdown.isEmpty {
                TripPlannerEstimatedCostBreakdownCard(
                    breakdown: estimatedCostBreakdown,
                    totalAmount: Double(estimatedTripCostPerPerson ?? 0),
                    currencyCode: currencyCode
                )
            }

            TripPlannerVisaSummaryCard(
                headline: visaSummaryValue,
                badges: visaBadges,
                summaries: visibleVisaSummaries,
                hiddenSummaryCount: hiddenVisaSummaryCount,
                tripLengthDays: tripLengthDays,
                passportLabel: passportLabel,
                isGroupTrip: isGroupTrip,
                allClearMessage: visaAllClearMessage
            )
        }
    }

    private var estimatedCostDetail: String {
        guard let tripLengthDays else {
            return String(localized: "trip_planner.stats.estimate_when_dates_set")
        }
        return AppNumberFormatting.localizedDigits(
            in: String(
                format: String(localized: "trip_planner.stats.estimated_cost_detail_format"),
                locale: AppDisplayLocale.current,
                tripLengthDays
            )
        )
    }

    private var dailySpendDetail: String {
        if !weightedCountryDays.isEmpty {
            let travelDayCount = normalizedDayPlans.filter { $0.kind == .travel }.count
            if travelDayCount > 0 {
                return String(format: String(localized: "trip_planner.stats.weighted_excluding_travel_days_format"), locale: AppDisplayLocale.current, travelDayCount)
            }
            return String(localized: "trip_planner.stats.weighted_by_itinerary")
        }
        guard let averageAffordability else { return String(localized: "trip_planner.stats.across_selected_countries") }
        switch averageAffordability {
        case 80...:
            return String(localized: "trip_planner.stats.budget_friendly")
        case 60..<80:
            return String(localized: "trip_planner.stats.pretty_balanced")
        case 40..<60:
            return String(localized: "trip_planner.stats.mid_range_to_pricey")
        default:
            return String(localized: "trip_planner.stats.expensive")
        }
    }

    private var visaSummaryValue: String {
        if !overstayRiskCountries.isEmpty {
            return String(localized: "trip_planner.visa.plan_needed")
        }
        if isGroupTrip, affectedTravelerCount > 0 {
            return String(format: String(localized: "trip_planner.visa.traveler_prep_format"), locale: AppDisplayLocale.current, affectedTravelerCount)
        }
        if allCountriesVisaFreeForTrip {
            return String(localized: "trip_planner.visa.none_required")
        }
        if allCountriesNeedNoAdvanceVisa {
            return String(localized: "trip_planner.visa.no_advance_needed")
        }
        return String(format: String(localized: "trip_planner.visa.stops_to_prep_format"), locale: AppDisplayLocale.current, visaPrepCountries.count)
    }

    private var monthSummaryText: String {
        let formatter = DateFormatter()
        formatter.locale = AppDisplayLocale.current
        return String(format: String(localized: "trip_planner.stats.month_timing_format"), locale: AppDisplayLocale.current, formatter.monthSymbols[selectedMonth - 1])
    }

    private func average(of values: [Int]) -> Int? {
        guard !values.isEmpty else { return nil }
        return Int((Double(values.reduce(0, +)) / Double(values.count)).rounded())
    }

    private func estimatedDailySpendPerTraveler(for country: Country) -> Double? {
        let hotel = accommodationCostPerNight(for: country)
        let food = country.dailySpendFoodUsd ?? 0
        let activities = country.dailySpendActivitiesUsd ?? 0
        let total = country.dailySpendTotalUsd
        let uncategorized = max((total ?? 0) - hotel - food - activities, 0)

        if let total, total > 0 {
            let adjustedTotal = food + activities + uncategorized + hotel
            return adjustedTotal > 0 ? adjustedTotal : total
        }

        let componentTotal = hotel + food + activities
        return componentTotal > 0 ? componentTotal : nil
    }

    private func accommodationCostPerNight(for country: Country) -> Double {
        guard let hotel = country.dailySpendHotelUsd, hotel > 0 else { return 0 }
        if isGroupTrip, travelerCount > 1 {
            return hotel / Double(travelerCount)
        }
        return hotel
    }

    private func otherDailyCost(for country: Country) -> Double {
        let hotel = accommodationCostPerNight(for: country)
        let food = country.dailySpendFoodUsd ?? 0
        let activities = country.dailySpendActivitiesUsd ?? 0
        let total = country.dailySpendTotalUsd ?? 0
        return max(total - hotel - food - activities, 0)
    }

    private func overnightCountry(for index: Int) -> Country? {
        guard normalizedDayPlans.indices.contains(index) else { return nil }

        let plan = normalizedDayPlans[index]
        if plan.kind == .country,
           let countryId = plan.countryId,
           let country = countryByID[countryId] {
            return country
        }

        for followingIndex in normalizedDayPlans.indices where followingIndex > index {
            let followingPlan = normalizedDayPlans[followingIndex]
            guard followingPlan.kind == .country,
                  let countryId = followingPlan.countryId,
                  let country = countryByID[countryId] else {
                continue
            }
            return country
        }

        return nil
    }

    private var overstayWarningText: String {
        let countriesText = overstayRiskCountries.map { "\($0.flagEmoji) \($0.name)" }.joined(separator: ", ")
        guard let tripLengthDays else {
            return String(localized: "trip_planner.visa.overstay_warning_generic")
        }
        return String(format: String(localized: "trip_planner.visa.overstay_warning_format"), locale: AppDisplayLocale.current, countriesText, tripLengthDays)
    }

    private var visaBadges: [String] {
        var badges: [String] = []

        if !countries.isEmpty {
            badges.append(String(format: String(localized: "trip_planner.visa.stop_count_format"), locale: AppDisplayLocale.current, countries.count))
        }

        if isGroupTrip {
            badges.append(String(format: String(localized: "trip_planner.visa.traveler_count_format"), locale: AppDisplayLocale.current, travelerCount))
            if !groupVisaNeeds.isEmpty {
                badges.append(String(format: String(localized: "trip_planner.visa.flag_count_format"), locale: AppDisplayLocale.current, groupVisaNeeds.count))
            }
        } else if !visaPrepCountries.isEmpty {
            badges.append(String(format: String(localized: "trip_planner.visa.stop_prep_count_format"), locale: AppDisplayLocale.current, visaPrepCountries.count))
        }

        if let tripLengthDays {
            badges.append(String(format: String(localized: "trip_planner.visa.day_count_format"), locale: AppDisplayLocale.current, tripLengthDays))
        }

        return badges
    }

    private var visaAllClearMessage: String? {
        if isGroupTrip, groupVisaNeeds.isEmpty {
            return String(localized: "trip_planner.visa.group_all_clear")
        }
        if allCountriesVisaFreeForTrip {
            return String(localized: "trip_planner.visa.every_stop_visa_free")
        }
        if allCountriesNeedNoAdvanceVisa {
            return String(localized: "trip_planner.visa.every_stop_no_advance")
        }
        return nil
    }
}

private struct TripPlannerTravelerVisaNeed: Identifiable, Hashable {
    let travelerId: UUID
    let travelerName: String
    let countryID: String
    let countryName: String
    let countryFlag: String
    let passportLabel: String
    let visaType: String
    let allowedDays: Int?
    let exceedsAllowedStay: Bool

    var id: String {
        "\(travelerId.uuidString)::\(countryID)"
    }

    func summaryText(tripLengthDays: Int?) -> String {
        if exceedsAllowedStay, let tripLengthDays, let allowedDays {
            return String(format: String(localized: "trip_planner.visa.traveler_overstay_summary_format"), locale: AppDisplayLocale.current, travelerName, countryFlag, countryName, passportLabel, allowedDays, tripLengthDays)
        }

        return String(format: String(localized: "trip_planner.visa.traveler_prep_summary_format"), locale: AppDisplayLocale.current, travelerName, countryFlag, countryName, passportLabel)
    }
}

private struct TripPlannerVisaSummary: Identifiable, Hashable {
    let countryID: String
    let countryName: String
    let countryFlag: String
    var passportLabels: [String]
    var travelerNames: [String]
    var travelerCount: Int
    let allowedDays: Int?
    var exceedsAllowedStay: Bool
    let visaType: String?

    init(
        countryID: String,
        countryName: String,
        countryFlag: String,
        passportLabels: [String],
        travelerNames: [String],
        travelerCount: Int,
        allowedDays: Int?,
        exceedsAllowedStay: Bool,
        visaType: String?
    ) {
        self.countryID = countryID
        self.countryName = countryName
        self.countryFlag = countryFlag
        self.passportLabels = passportLabels
        self.travelerNames = travelerNames
        self.travelerCount = travelerCount
        self.allowedDays = allowedDays
        self.exceedsAllowedStay = exceedsAllowedStay
        self.visaType = visaType
    }

    init(need: TripPlannerTravelerVisaNeed) {
        self.init(
            countryID: need.countryID,
            countryName: need.countryName,
            countryFlag: need.countryFlag,
            passportLabels: [need.passportLabel],
            travelerNames: [need.travelerName],
            travelerCount: 1,
            allowedDays: need.allowedDays,
            exceedsAllowedStay: need.exceedsAllowedStay,
            visaType: need.visaType
        )
    }

    var id: String { countryID }

    mutating func add(_ need: TripPlannerTravelerVisaNeed) {
        travelerCount += 1
        exceedsAllowedStay = exceedsAllowedStay || need.exceedsAllowedStay
        travelerNames = Array(NSOrderedSet(array: travelerNames + [need.travelerName])) as? [String] ?? travelerNames
        passportLabels = Array(NSOrderedSet(array: passportLabels + [need.passportLabel])) as? [String] ?? passportLabels
    }
}

private struct TripPlannerVisaSummaryCard: View {
    let headline: String
    let badges: [String]
    let summaries: [TripPlannerVisaSummary]
    let hiddenSummaryCount: Int
    let tripLengthDays: Int?
    let passportLabel: String
    let isGroupTrip: Bool
    let allClearMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    Circle()
                        .fill(iconBackgroundColor)
                        .frame(width: 40, height: 40)

                    Image(systemName: iconName)
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.black.opacity(0.75))
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("trip_planner.visa.title")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.black.opacity(0.58))

                    Text(headline)
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(.black)
                }
            }

            if !badges.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(badges, id: \.self) { badge in
                            TripPlannerBadge(text: badge)
                        }
                    }
                }
            }

            if let allClearMessage, summaries.isEmpty {
                TripPlannerInfoCard(
                    text: allClearMessage,
                    systemImage: "checkmark.seal.fill"
                )
            } else {
                VStack(spacing: 10) {
                    ForEach(summaries) { summary in
                        TripPlannerVisaCountryRow(
                            summary: summary,
                            tripLengthDays: tripLengthDays,
                            passportLabel: passportLabel,
                            isGroupTrip: isGroupTrip
                        )
                    }
                }

                if hiddenSummaryCount > 0 {
                    TripPlannerInfoCard(
                        text: String(format: String(localized: "trip_planner.visa.hidden_summary_format"), locale: AppDisplayLocale.current, hiddenSummaryCount),
                        systemImage: "ellipsis.circle.fill"
                    )
                }
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color.white.opacity(0.93))
        )
    }

    private var iconName: String {
        summaries.contains(where: \.exceedsAllowedStay) ? "exclamationmark.triangle.fill" : "globe.badge.chevron.backward"
    }

    private var iconBackgroundColor: Color {
        summaries.contains(where: \.exceedsAllowedStay)
            ? Color(red: 0.94, green: 0.84, blue: 0.73)
            : Color.black.opacity(0.08)
    }
}

private struct TripPlannerVisaCountryRow: View {
    let summary: TripPlannerVisaSummary
    let tripLengthDays: Int?
    let passportLabel: String
    let isGroupTrip: Bool

    private var countryDestination: Country {
        Country(
            iso2: summary.countryID,
            name: summary.countryName,
            score: nil
        )
    }

    private var travelerPreview: String {
        let names = summary.travelerNames
        guard !names.isEmpty else { return "" }
        return ListFormatter.localizedString(byJoining: names)
    }

    private var statusText: String {
        if summary.exceedsAllowedStay, let tripLengthDays, let allowedDays = summary.allowedDays {
            if isGroupTrip, summary.travelerCount > 0 {
                return String(format: String(localized: "trip_planner.visa.group_overstay_status_format"), locale: AppDisplayLocale.current, travelerPreview, allowedDays, tripLengthDays)
            }
            return String(format: String(localized: "trip_planner.visa.solo_overstay_status_format"), locale: AppDisplayLocale.current, allowedDays, tripLengthDays)
        }

        if isGroupTrip, summary.travelerCount > 0 {
            if summary.travelerCount == 1 {
                return String(format: String(localized: "trip_planner.visa.one_traveler_needs_visa_format"), locale: AppDisplayLocale.current, travelerPreview)
            }
            return String(format: String(localized: "trip_planner.visa.multiple_travelers_need_visa_format"), locale: AppDisplayLocale.current, travelerPreview)
        }

        let label = summary.passportLabels.first ?? passportLabel
        let country = Country(iso2: summary.countryID, name: summary.countryName, score: nil).applyingVisa(
            visaEaseScore: nil,
            visaType: summary.visaType,
            visaAllowedDays: summary.allowedDays,
            visaFeeUsd: nil,
            visaNotes: nil,
            visaSourceUrl: nil,
            visaPassportCode: nil,
            visaPassportLabel: label,
            visaRecommendedPassportLabel: nil
        )
        return CountryVisaHelpers.headline(for: country, passportLabel: label)
    }

    var body: some View {
        NavigationLink {
            CountryDetailView(country: countryDestination)
        } label: {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("\(summary.countryFlag) \(CountrySelectionFormatter.localizedName(for: summary.countryID))")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.black)

                    Text(statusText)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.black.opacity(0.78))
                }

                Spacer(minLength: 0)

                Image(systemName: summary.exceedsAllowedStay ? "exclamationmark.triangle.fill" : "chevron.forward.circle.fill")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.black.opacity(0.42))
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color(red: 0.98, green: 0.97, blue: 0.95).opacity(0.92))
            )
        }
        .buttonStyle(.plain)
    }
}

private struct TripPlannerScoreHighlightCard: View {
    let title: String
    let subtitle: String
    let score: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.black.opacity(0.62))
                .lineLimit(2)
                .minimumScaleFactor(0.8)

            if let score {
                ScorePill(score: score)
                    .fixedSize(horizontal: true, vertical: true)
            } else {
                Text("trip_planner.stats.na")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.black)
                    .fixedSize(horizontal: true, vertical: true)
            }

            Text(subtitle)
                .font(.system(size: 12))
                .foregroundStyle(.black.opacity(0.66))
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white.opacity(0.93))
        )
    }
}

private struct TripPlannerScoreAverage: Identifiable {
    let title: String
    let subtitle: String
    let score: Int?

    var id: String { title }
}

private struct TripPlannerCategoryAverageCard: View {
    let metric: TripPlannerScoreAverage

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(metric.title)
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(.black)
                .lineLimit(2)
                .minimumScaleFactor(0.78)

            if let score = metric.score {
                ScorePill(score: score)
                    .fixedSize(horizontal: true, vertical: true)
            } else {
                Text("trip_planner.stats.na")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.black.opacity(0.58))
                    .fixedSize(horizontal: true, vertical: true)
            }

            Text(metric.subtitle)
                .font(.system(size: 12))
                .foregroundStyle(.black.opacity(0.66))
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 104, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white.opacity(0.91))
        )
    }
}

private struct TripPlannerCostBreakdownLine: Identifiable {
    let title: String
    let amount: Double
    let detail: String

    var id: String { title }
}

private struct TripPlannerEstimatedCostBreakdownCard: View {
    @EnvironmentObject private var currencyPreferenceStore: CurrencyPreferenceStore

    let breakdown: [TripPlannerCostBreakdownLine]
    let totalAmount: Double
    let currencyCode: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("trip_planner.cost_breakdown.title")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(.black)

            ForEach(breakdown) { line in
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(line.title)
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.black)

                        Text(line.detail)
                            .font(.system(size: 12))
                            .foregroundStyle(.black.opacity(0.62))
                    }

                    Spacer()

                    AppCurrencyAmountLabel(
                        amount: TripPlannerCurrencyDisplay.amountFromUSD(
                            line.amount,
                            currencyCode: currencyCode,
                            snapshot: currencyPreferenceStore.tripExchangeRateSnapshot
                        ),
                        currencyCode: currencyCode,
                        font: .system(size: 13, weight: .bold),
                        fontSize: 13,
                        color: .black,
                        minimumFractionDigits: 2
                    )
                }
            }

            Divider()

            HStack {
                Text("trip_planner.cost_breakdown.estimated_total")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.black)

                Spacer()

                AppCurrencyAmountLabel(
                    amount: TripPlannerCurrencyDisplay.amountFromUSD(
                        totalAmount,
                        currencyCode: currencyCode,
                        snapshot: currencyPreferenceStore.tripExchangeRateSnapshot
                    ),
                    currencyCode: currencyCode,
                    font: .system(size: 14, weight: .black),
                    fontSize: 14,
                    color: .black,
                    minimumFractionDigits: 2
                )
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color.white.opacity(0.92))
        )
    }

}

private struct TripPlannerCountryLanguageProfile: Decodable {
    let countryISO2: String
    let languages: [TripPlannerCountryLanguageCoverage]

    enum CodingKeys: String, CodingKey {
        case countryISO2 = "country_iso2"
        case languages
    }
}

private struct TripPlannerCountryLanguageCoverage: Decodable, Hashable {
    let code: String
    let type: String
    let coverage: Double
}

private actor TripPlannerCountryLanguageProfileStore {
    static let shared = TripPlannerCountryLanguageProfileStore()

    private var cache: [String: TripPlannerCountryLanguageProfile] = [:]
    private var missingISO2: Set<String> = []

    func profile(for iso2: String) async throws -> TripPlannerCountryLanguageProfile? {
        let normalizedISO2 = iso2.uppercased()

        if let cached = cache[normalizedISO2] {
            return cached
        }

        if missingISO2.contains(normalizedISO2) {
            return nil
        }

        let response: PostgrestResponse<[TripPlannerCountryLanguageProfile]> = try await SupabaseManager.shared.client
            .from("country_language_profiles")
            .select("country_iso2,languages")
            .eq("country_iso2", value: normalizedISO2)
            .limit(1)
            .execute()

        guard let profile = response.value.first else {
            missingISO2.insert(normalizedISO2)
            return nil
        }

        cache[normalizedISO2] = profile
        return profile
    }
}

private enum TripPlannerGroupLanguageCompatibilityScorer {
    static func score(
        travelerLanguages: [Profile.LanguageJSON],
        countryProfile: TripPlannerCountryLanguageProfile
    ) -> Int? {
        guard !countryProfile.languages.isEmpty else { return 0 }

        let spokenCodes = Set(
            travelerLanguages.flatMap { language in
                Array(LanguageRepository.shared.compatibilityLanguageCodes(for: language.code))
            }
        )

        guard !spokenCodes.isEmpty else { return nil }

        let countryCodes = Set(
            countryProfile.languages.flatMap { coverage in
                Array(LanguageRepository.shared.compatibilityLanguageCodes(for: coverage.code))
            }
        )

        return spokenCodes.isDisjoint(with: countryCodes) ? 0 : 100
    }
}

private struct TripPlannerStatPill: View {
    let title: String
    let detail: String
    private let valueText: String?
    private let valueView: AnyView?
    var accessorySystemImage: String? = nil
    var action: (() -> Void)? = nil

    init(
        title: String,
        value: String,
        detail: String,
        accessorySystemImage: String? = nil,
        action: (() -> Void)? = nil
    ) {
        self.title = title
        self.detail = detail
        self.valueText = value
        self.valueView = nil
        self.accessorySystemImage = accessorySystemImage
        self.action = action
    }

    init<V: View>(
        title: String,
        detail: String,
        accessorySystemImage: String? = nil,
        action: (() -> Void)? = nil,
        @ViewBuilder valueView: () -> V
    ) {
        self.title = title
        self.detail = detail
        self.valueText = nil
        self.valueView = AnyView(valueView())
        self.accessorySystemImage = accessorySystemImage
        self.action = action
    }

    var body: some View {
        Group {
            if let action {
                Button(action: action) {
                    content
                }
                .buttonStyle(.plain)
            } else {
                content
            }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Text(title)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.black.opacity(0.62))

                Spacer(minLength: 0)

                if let accessorySystemImage {
                    Image(systemName: accessorySystemImage)
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.black.opacity(0.46))
                }
            }

            if let valueView {
                valueView
            } else if let valueText {
                Text(valueText)
                    .font(.system(size: 21, weight: .bold))
                    .foregroundStyle(.black)
            }

            Text(detail)
                .font(.system(size: 12))
                .foregroundStyle(.black.opacity(0.66))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white.opacity(0.9))
        )
    }
}

private extension Array where Element == Double {
    var averageOrZero: Double {
        guard !isEmpty else { return 0 }
        return reduce(0, +) / Double(count)
    }
}

private struct TripPlannerAvailabilitySection: View {
    let trip: TripPlannerTrip

    private var overlaps: [TripPlannerAvailabilityOverlap] {
        TripPlannerAvailabilityCalculator.overlaps(for: trip)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if trip.availability.isEmpty {
                TripPlannerInfoCard(
                    text: trip.isGroupTrip
                        ? String(localized: "trip_planner.availability.summary_empty_group")
                        : String(localized: "trip_planner.availability.summary_empty_solo")
                    ,
                    systemImage: "calendar.badge.plus"
                )
            } else {
                TripPlannerAvailabilityCalendarBoard(trip: trip)

                VStack(alignment: .leading, spacing: 8) {
                    Text("trip_planner.availability.best_shared_windows")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.black)

                    if overlaps.isEmpty {
                        TripPlannerInfoCard(
                            text: String(localized: "trip_planner.availability.summary_no_shared_window"),
                            systemImage: "sparkles"
                        )
                    } else {
                        VStack(spacing: 10) {
                            ForEach(overlaps.prefix(3)) { overlap in
                                TripPlannerOverlapCard(overlap: overlap)
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct TripPlannerAvailabilityPreviewSection: View {
    let trip: TripPlannerTrip

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if trip.availability.isEmpty {
                TripPlannerInfoCard(
                    text: trip.isGroupTrip
                        ? String(localized: "trip_planner.availability.summary_empty_group")
                        : String(localized: "trip_planner.availability.summary_empty_solo"),
                    systemImage: "calendar.badge.plus"
                )
            } else {
                TripPlannerAvailabilityCalendarBoard(trip: trip)
            }
        }
    }
}

private struct TripPlannerAvailabilityCalendarBoard: View {
    let trip: TripPlannerTrip
    @State private var selectedMonthPage: Date

    init(trip: TripPlannerTrip) {
        self.trip = trip
        _selectedMonthPage = State(
            initialValue: TripPlannerAvailabilityCalculator.primaryDisplayMonth(for: trip)
                ?? TripPlannerAvailabilityCalculator.startOfMonth(for: Date())
        )
    }

    private var proposalsByParticipant: [(TripPlannerAvailabilityParticipant, [TripPlannerAvailabilityProposal])] {
        let currentUserId = SupabaseManager.shared.currentUserId
        let normalizedProposals = trip.normalizedAvailabilityProposals(currentUserId: currentUserId)
        return trip.availabilityParticipants(currentUserId: currentUserId).map { participant in
            let participantProposals = normalizedProposals.filter { $0.participantId == participant.id }
            return (participant, participantProposals)
        }
    }

    private var everyoneHasAvailability: Bool {
        !proposalsByParticipant.isEmpty && proposalsByParticipant.allSatisfy { !$0.1.isEmpty }
    }

    private var participantColors: [String: Color] {
        TripPlannerAvailabilityTheme.colors(for: proposalsByParticipant.map(\.0))
    }

    private var monthsToDisplay: [Date] {
        let calendar = Calendar.current
        let allDates = trip.normalizedAvailabilityProposals(currentUserId: SupabaseManager.shared.currentUserId).flatMap { [$0.startDate, $0.endDate] }

        guard
            let minDate = allDates.min(),
            let maxDate = allDates.max()
        else {
            if let primary = TripPlannerAvailabilityCalculator.primaryDisplayMonth(for: trip) {
                return [primary]
            }
            return []
        }

        let startMonth = TripPlannerAvailabilityCalculator.startOfMonth(for: minDate)
        let endMonth = TripPlannerAvailabilityCalculator.startOfMonth(for: maxDate)

        var months: [Date] = []
        var current = startMonth

        while current <= endMonth {
            months.append(current)
            guard let next = calendar.date(byAdding: .month, value: 1, to: current) else { break }
            current = next
        }

        return months
    }

    private var currentMonthPage: Date? {
        if monthsToDisplay.contains(selectedMonthPage) {
            return selectedMonthPage
        }
        return monthsToDisplay.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(proposalsByParticipant.enumerated()), id: \.1.0.id) { index, entry in
                        let participant = entry.0

                        TripPlannerAvailabilityParticipantBubble(
                            participant: participant,
                            color: participantColors[participant.id] ?? TripPlannerAvailabilityTheme.color(at: index),
                            isComplete: !entry.1.isEmpty
                        )
                    }

                    TripPlannerAvailabilityEveryoneBubble(isComplete: everyoneHasAvailability)
                }
            }

            if let currentMonthPage {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Button {
                            moveMonth(by: -1)
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(TripPlannerAvailabilityTheme.ink)
                                .frame(width: 32, height: 32)
                                .background(Circle().fill(Color.white.opacity(0.82)))
                        }
                        .buttonStyle(.plain)
                        .disabled(previousMonth == nil)
                        .opacity(previousMonth == nil ? 0.35 : 1)

                        Spacer()

                        Text(TripPlannerAvailabilityCalculator.monthTitle(for: currentMonthPage))
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(TripPlannerAvailabilityTheme.ink.opacity(0.68))

                        Spacer()

                        Button {
                            moveMonth(by: 1)
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(TripPlannerAvailabilityTheme.ink)
                                .frame(width: 32, height: 32)
                                .background(Circle().fill(Color.white.opacity(0.82)))
                        }
                        .buttonStyle(.plain)
                        .disabled(nextMonth == nil)
                        .opacity(nextMonth == nil ? 0.35 : 1)
                    }

                    TripPlannerAvailabilityMonthCard(
                        month: currentMonthPage,
                        proposalsByParticipant: proposalsByParticipant,
                        participantColors: participantColors
                    )
                }
            }
        }
        .onAppear {
            logParticipantResolution("appear")
        }
    }

    private var currentMonthIndex: Int? {
        guard let currentMonthPage else { return nil }
        return monthsToDisplay.firstIndex(of: currentMonthPage)
    }

    private var previousMonth: Date? {
        guard let index = currentMonthIndex, index > 0 else { return nil }
        return monthsToDisplay[index - 1]
    }

    private var nextMonth: Date? {
        guard let index = currentMonthIndex, index + 1 < monthsToDisplay.count else { return nil }
        return monthsToDisplay[index + 1]
    }

    private func moveMonth(by offset: Int) {
        guard let index = currentMonthIndex else { return }
        let nextIndex = index + offset
        guard monthsToDisplay.indices.contains(nextIndex) else { return }
        selectedMonthPage = monthsToDisplay[nextIndex]
    }

    private func logParticipantResolution(_ context: String) {
        let currentUserId = SupabaseManager.shared.currentUserId
        let participants = trip.availabilityParticipants(currentUserId: currentUserId)
        let normalizedProposals = trip.normalizedAvailabilityProposals(currentUserId: currentUserId)
        TripPlannerDebugLog.probe(
            "TripPlannerAvailabilityCalendarBoard.participants",
            "context=\(context) trip=\(TripPlannerDebugLog.tripLabel(trip)) current=\(TripPlannerDebugLog.userLabel(currentUserId)) owner=\(TripPlannerDebugLog.userLabel(trip.ownerId)) ownerSnapshot=\(trip.effectiveOwnerSnapshot?.displayName ?? "nil") participants=\(participants.map { "\($0.id)=\($0.name)" }.joined(separator: ",")) proposals=\(normalizedProposals.map { "\($0.participantId)=\($0.participantName):\($0.kind.rawValue)" }.joined(separator: ","))"
        )
    }
}

private struct TripPlannerAvailabilityMonthCard: View {
    let month: Date
    let proposalsByParticipant: [(TripPlannerAvailabilityParticipant, [TripPlannerAvailabilityProposal])]
    let participantColors: [String: Color]

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 7)

    private var daySlots: [Date?] {
        TripPlannerAvailabilityCalculator.daySlots(for: month)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(TripPlannerAvailabilityCalculator.monthTitle(for: month))
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(TripPlannerAvailabilityTheme.ink)

            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(TripPlannerAvailabilityCalculator.weekdaySymbols(), id: \.self) { symbol in
                    Text(symbol)
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(TripPlannerAvailabilityTheme.ink.opacity(0.55))
                        .frame(maxWidth: .infinity)
                }

                ForEach(Array(daySlots.enumerated()), id: \.offset) { _, day in
                    if let day {
                        TripPlannerAvailabilityDayCell(
                            date: day,
                            month: month,
                            proposalsByParticipant: proposalsByParticipant,
                            participantColors: participantColors
                        )
                    } else {
                        Color.clear
                            .frame(height: 44)
                    }
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white.opacity(0.72))
        )
    }
}

private struct TripPlannerAvailabilityDayCell: View {
    let date: Date
    let month: Date
    let proposalsByParticipant: [(TripPlannerAvailabilityParticipant, [TripPlannerAvailabilityProposal])]
    let participantColors: [String: Color]

    private var inMonth: Bool {
        Calendar.current.isDate(date, equalTo: month, toGranularity: .month)
    }

    private var availableColors: [Color] {
        proposalsByParticipant.enumerated().compactMap { index, entry in
            let hasAvailability = entry.1.contains { proposal in
                TripPlannerAvailabilityCalculator.includes(date: date, in: proposal)
            }
            guard hasAvailability else { return nil }
            return participantColors[entry.0.id] ?? TripPlannerAvailabilityTheme.color(at: index)
        }
    }

    private var isSharedDay: Bool {
        !availableColors.isEmpty && availableColors.count == proposalsByParticipant.count
    }

    var body: some View {
        VStack(spacing: 3) {
            Text("\(Calendar.current.component(.day, from: date))")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(textColor)

            HStack(spacing: 2) {
                ForEach(Array(availableColors.prefix(3).enumerated()), id: \.offset) { _, color in
                    Circle()
                        .fill(color)
                        .frame(width: 5, height: 5)
                }
            }
            .frame(height: 6)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 44)
        .background(background)
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(borderColor, lineWidth: 1)
        )
        .opacity(inMonth ? 1 : 0.35)
    }

    private var background: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(backgroundColor)
    }

    private var backgroundColor: Color {
        if isSharedDay {
            return TripPlannerAvailabilityTheme.gold
        }
        if !availableColors.isEmpty {
            return Color.white.opacity(0.92)
        }
        return Color.white.opacity(0.48)
    }

    private var borderColor: Color {
        if isSharedDay {
            return TripPlannerAvailabilityTheme.goldDeep.opacity(0.34)
        }
        if !availableColors.isEmpty {
            return TripPlannerAvailabilityTheme.ink.opacity(0.1)
        }
        return .clear
    }

    private var textColor: Color {
        TripPlannerAvailabilityTheme.ink
    }
}

private struct TripPlannerProposalChip: View {
    let proposal: TripPlannerAvailabilityProposal
    let color: Color

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)

            Text(TripPlannerAvailabilityCalculator.label(for: proposal))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.black)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            Capsule()
                .fill(Color.white.opacity(0.88))
        )
    }
}

private struct TripPlannerOverlapCard: View {
    let overlap: TripPlannerAvailabilityOverlap

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: overlap.isFullMatch ? "checkmark.seal.fill" : "calendar.badge.clock")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(.black)

            VStack(alignment: .leading, spacing: 4) {
                Text(TripPlannerDateFormatter.rangeText(start: overlap.startDate, end: overlap.endDate) ?? String(localized: "trip_planner.availability.shared_window"))
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.black)

                Text(overlap.isFullMatch
                    ? String(localized: "trip_planner.availability.overlap_full_match")
                    : String(
                        format: String(localized: "trip_planner.availability.overlap_partial_match"),
                        locale: AppDisplayLocale.current,
                        overlap.exactParticipantCount,
                        overlap.totalParticipantCount
                    ))
                    .font(.system(size: 13))
                    .foregroundStyle(.black.opacity(0.68))
            }

            Spacer()
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white.opacity(0.78))
        )
    }
}

private struct TripPlannerSavedTripCard: View {
    @EnvironmentObject private var sessionManager: SessionManager
    @State private var hasLoggedInitialAppearance = false
    let trip: TripPlannerTrip
    let isNewSharedTrip: Bool
    let currentUserSnapshot: TripPlannerFriendSnapshot?
    let ownerSnapshot: TripPlannerFriendSnapshot?
    let onOpen: () -> Void
    let onDelete: () -> Void
    private let profileService = ProfileService(supabase: SupabaseManager.shared)

    private var isDisplayedGroupTrip: Bool {
        travelerChips.count > 1
            || (trip.ownerId != nil && trip.ownerId != sessionManager.userId)
    }

    private var ownerChip: TripPlannerTravelerChip? {
        guard let ownerId = trip.ownerId,
              ownerId != sessionManager.userId,
              !trip.friends.contains(where: { $0.id == ownerId }) else {
            return nil
        }

        if let ownerSnapshot = ownerSnapshot ?? trip.effectiveOwnerSnapshot {
            return TripPlannerTravelerChip(
                id: ownerSnapshot.id.uuidString,
                name: ownerSnapshot.displayName,
                username: ownerSnapshot.username,
                avatarURL: ownerSnapshot.avatarURL
            )
        }

        if let cachedProfile = profileService.memoryCachedProfile(userId: ownerId) {
            return TripPlannerTravelerChip(
                id: cachedProfile.id.uuidString,
                name: cachedProfile.tripDisplayName,
                username: cachedProfile.username,
                avatarURL: cachedProfile.avatarUrl
            )
        }

        return nil
    }

    private var currentUserChip: TripPlannerTravelerChip? {
        if let currentUserSnapshot {
            return TripPlannerTravelerChip(
                id: currentUserSnapshot.id.uuidString,
                name: String(localized: "trip_planner.you"),
                username: currentUserSnapshot.username,
                avatarURL: currentUserSnapshot.avatarURL
            )
        }

        guard let currentUserId = sessionManager.userId,
              !trip.friends.contains(where: { $0.id == currentUserId }) else {
            return nil
        }

        if let cachedProfile = profileService.memoryCachedProfile(userId: currentUserId) {
            return TripPlannerTravelerChip(
                id: cachedProfile.id.uuidString,
                name: String(localized: "trip_planner.you"),
                username: cachedProfile.username,
                avatarURL: cachedProfile.avatarUrl
            )
        }

        return TripPlannerTravelerChip(
            id: currentUserId.uuidString,
            name: String(localized: "trip_planner.you"),
            username: String(localized: "trip_planner.you"),
            avatarURL: nil
        )
    }

    private var travelerChips: [TripPlannerTravelerChip] {
        var chips: [TripPlannerTravelerChip] = []

        let participantSnapshots: [TripPlannerFriendSnapshot]
        if trip.friends.isEmpty {
            participantSnapshots = zip(trip.friendIds, trip.friendNames).map { id, name in
                TripPlannerFriendSnapshot(
                    id: id,
                    displayName: name,
                    username: name.replacingOccurrences(of: " ", with: "").lowercased(),
                    avatarURL: nil
                )
            }
        } else {
            participantSnapshots = trip.friends
        }

        if let currentUserChip {
            chips.append(currentUserChip)
        }

        if let ownerChip {
            chips.append(ownerChip)
        }

        chips.append(contentsOf: participantSnapshots.map {
            TripPlannerTravelerChip(
                id: $0.id.uuidString,
                name: $0.displayName,
                username: $0.username,
                avatarURL: $0.avatarURL
            )
        })

        var seen = Set<String>()
        return chips.filter { seen.insert($0.id).inserted }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    if isNewSharedTrip {
                        HStack(spacing: 6) {
                            Image(systemName: "bell.badge.fill")
                                .font(.system(size: 11, weight: .black))

                            Text("trip_planner.shared_trip.new_badge")
                                .font(.system(size: 11, weight: .black))
                                .tracking(0.3)
                        }
                        .foregroundStyle(Color(red: 0.52, green: 0.24, blue: 0.08))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            Capsule()
                                .fill(Color.white.opacity(0.78))
                        )
                    }

                    Text(trip.title)
                        .font(.system(size: 24, weight: .black, design: .rounded))
                        .foregroundStyle(.black)
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)

                    Text(isDisplayedGroupTrip ? String(localized: "trip_planner.detail.group_trip") : String(localized: "trip_planner.detail.solo_trip"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.black.opacity(0.62))
                }

                Spacer()

                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.black)
                        .padding(10)
                        .background(Circle().fill(Color.white.opacity(0.75)))
                }
                .buttonStyle(.plain)
            }

            if let rangeText = TripPlannerDateFormatter.rangeText(start: trip.startDate, end: trip.endDate) {
                Label(rangeText, systemImage: "calendar")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.black.opacity(0.8))
            }

            if !travelerChips.isEmpty {
                HStack(alignment: .center, spacing: 14) {
                    TripPlannerAvatarStack(travelers: travelerChips)
                    TripPlannerTravelerNameList(travelers: travelerChips)
                }
            }

            TripPlannerSavedTripCountryPreview(countryIds: trip.countryIds)

            if !trip.notes.isEmpty {
                Text(trip.notes)
                    .font(.system(size: 14))
                    .foregroundStyle(.black.opacity(0.74))
            }

        }
        .padding(18)
        .contentShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .onTapGesture(perform: onOpen)
        .background(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(Color(red: 0.97, green: 0.94, blue: 0.88).opacity(0.94))
                .overlay(
                    RoundedRectangle(cornerRadius: 28, style: .continuous)
                        .stroke(.white.opacity(0.45), lineWidth: 1)
                )
        )
        .shadow(color: .black.opacity(0.1), radius: 10, y: 6)
        .onAppear {
            guard !hasLoggedInitialAppearance else { return }
            hasLoggedInitialAppearance = true
            TripPlannerDebugLog.probe(
                "TripPlannerSavedTripCard.onAppear",
                TripPlannerDebugLog.tripCardState(
                    trip: trip,
                    ownerSnapshot: ownerSnapshot ?? trip.effectiveOwnerSnapshot,
                    travelerCount: travelerChips.count
                )
            )
            TripPlannerDebugLog.message(
                "Saved trip card appeared \(TripPlannerDebugLog.tripCardState(trip: trip, ownerSnapshot: ownerSnapshot ?? trip.effectiveOwnerSnapshot, travelerCount: travelerChips.count))"
            )
        }
    }
}

private struct TripPlannerNotificationSummary: View {
    let count: Int

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: count > 0 ? "bell.badge.fill" : "bell")
                .font(.system(size: 20, weight: .semibold))
                .frame(width: 39, height: 39)
                .background(.white.opacity(0.8), in: Circle())
            VStack(alignment: .leading, spacing: 3) {
                Text("Trip notifications")
                    .font(.system(size: 15, weight: .bold))
                Text(count == 0 ? "You're caught up" : "\(count) new updates")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.black.opacity(0.62))
            }
            Spacer()
            if count > 0 {
                Text(count > 99 ? "99+" : String(count))
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(.red, in: Capsule())
            }
            Image(systemName: "chevron.right").font(.caption.bold())
        }
        .foregroundStyle(.black)
        .padding(12)
        .background(Color(red: 0.97, green: 0.94, blue: 0.88).opacity(0.95),
                    in: RoundedRectangle(cornerRadius: 18))
        .accessibilityElement(children: .combine)
    }
}

private struct TripPlannerNotificationCenterView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var inbox: SharedTripInboxStore
    let trips: [TripPlannerTrip]
    let onOpen: (TripPlannerTrip) -> Void

    private var isEmpty: Bool { inbox.notifications.isEmpty && inbox.expenseNotifications.isEmpty }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if isEmpty {
                        Label("No trip updates yet", systemImage: "bell.slash")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(24)
                    }
                    if !inbox.notifications.isEmpty {
                        Text("Shared trips").font(.headline)
                        ForEach(inbox.notifications) { entry in
                            HStack(alignment: .center, spacing: 10) {
                                Button {
                                    inbox.markSeen(tripId: entry.trip.id)
                                    onOpen(trips.first(where: { $0.id == entry.trip.id }) ?? entry.trip)
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: "airplane.departure")
                                            .font(.title3)
                                            .frame(width: 34, height: 34)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(entry.trip.title).font(.subheadline.bold())
                                            Text("Added to your planner").font(.caption).foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                Button {
                                    inbox.markSeen(tripId: entry.trip.id)
                                } label: {
                                    Image(systemName: "xmark.circle").font(.title3)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Dismiss shared trip update")
                            }
                            .padding(12)
                            .background(Color.white.opacity(0.9), in: RoundedRectangle(cornerRadius: 14))
                        }
                    }
                    if !inbox.expenseNotifications.isEmpty {
                        Text("Expense updates").font(.headline)
                        ForEach(inbox.expenseNotifications) { entry in
                            Button {
                                Task {
                                    await inbox.markExpenseSeen(id: entry.id)
                                    if let trip = trips.first(where: { $0.id == entry.tripId }) {
                                        onOpen(trip)
                                    }
                                }
                            } label: {
                                HStack(alignment: .center, spacing: 10) {
                                    TripPlannerAvatarView(name: entry.message, username: "",
                                        avatarURL: entry.avatarURL, size: 36)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(entry.message).font(.subheadline.weight(entry.readAt == nil ? .bold : .medium))
                                        Text(AppDateFormatting.dateString(from: entry.createdAt, dateStyle: .medium))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 4)
                                    if entry.readAt == nil { Circle().fill(.blue).frame(width: 8, height: 8) }
                                }
                                .padding(12)
                                .background(Color.white.opacity(0.9), in: RoundedRectangle(cornerRadius: 14))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(16)
            }
            .foregroundStyle(.black)
            .background(Color(red: 0.98, green: 0.95, blue: 0.89).ignoresSafeArea())
            .navigationTitle("Trip notifications")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .task { await inbox.refreshExpenseInbox() }
            .refreshable { await inbox.refresh() }
        }
        .presentationDetents([.large])
    }
}

private struct TripPlannerLoadingStateCard: View {
    var body: some View {
        VStack(spacing: 14) {
            ProgressView()
                .tint(.black.opacity(0.82))

            Text("trip_planner.loading_trips")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(.black)
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(Color(red: 0.97, green: 0.94, blue: 0.88).opacity(0.94))
                .overlay(
                    RoundedRectangle(cornerRadius: 28, style: .continuous)
                        .stroke(.white.opacity(0.45), lineWidth: 1)
                )
        )
        .shadow(color: .black.opacity(0.1), radius: 10, y: 6)
    }
}

private struct TripPlannerEmptyStateCard: View {
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "suitcase.rolling.fill")
                .font(.system(size: 32))
                .foregroundStyle(.black.opacity(0.82))

            Text("trip_planner.empty.title")
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(.black)

            Text("trip_planner.empty.subtitle")
                .font(.system(size: 15))
                .multilineTextAlignment(.center)
                .foregroundStyle(.black.opacity(0.72))

            Text("trip_planner.empty.cta")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(.black)
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .background(
                    Capsule()
                        .fill(Color.white.opacity(0.9))
                )
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(Color(red: 0.97, green: 0.94, blue: 0.88).opacity(0.94))
                .overlay(
                    RoundedRectangle(cornerRadius: 28, style: .continuous)
                        .stroke(.white.opacity(0.45), lineWidth: 1)
                )
        )
        .shadow(color: .black.opacity(0.1), radius: 10, y: 6)
    }
}

private struct TripPlannerEditableSectionCard<Accessory: View, Content: View>: View {
    let title: String
    let subtitle: String
    let accessory: Accessory
    let content: Content

    init(
        title: String,
        subtitle: String,
        @ViewBuilder accessory: () -> Accessory,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.accessory = accessory()
        self.content = content()
    }

    var body: some View {
        let hasSubtitle = !subtitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: hasSubtitle ? 4 : 0) {
                    Text(title)
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(.black)

                    if hasSubtitle {
                        Text(subtitle)
                            .font(.system(size: 14))
                            .foregroundStyle(.black.opacity(0.68))
                    }
                }

                Spacer()
                accessory
            }

            content
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(Color(red: 0.97, green: 0.94, blue: 0.88).opacity(0.94))
                .overlay(
                    RoundedRectangle(cornerRadius: 28, style: .continuous)
                        .stroke(.white.opacity(0.45), lineWidth: 1)
                )
        )
        .shadow(color: .black.opacity(0.1), radius: 10, y: 6)
    }
}

private struct TripPlannerSectionCard<Content: View>: View {
    let title: String
    let subtitle: String
    let content: Content

    init(
        title: String,
        subtitle: String,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: subtitle.isEmpty ? 0 : 4) {
                Text(title)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.black)

                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 14))
                        .foregroundStyle(.black.opacity(0.68))
                }
            }

            content
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(Color(red: 0.97, green: 0.94, blue: 0.88).opacity(0.94))
                .overlay(
                    RoundedRectangle(cornerRadius: 28, style: .continuous)
                        .stroke(.white.opacity(0.45), lineWidth: 1)
                )
        )
        .shadow(color: .black.opacity(0.1), radius: 10, y: 6)
    }
}

private struct TripPlannerNavigationSectionCard<Content: View>: View {
    let title: String
    let subtitle: String
    let content: Content

    init(
        title: String,
        subtitle: String,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.content = content()
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: subtitle.isEmpty ? 0 : 4) {
                    Text(title)
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(.black)

                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 14))
                            .foregroundStyle(.black.opacity(0.68))
                    }
                }

                content
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .fill(Color(red: 0.97, green: 0.94, blue: 0.88).opacity(0.94))
                    .overlay(
                        RoundedRectangle(cornerRadius: 28, style: .continuous)
                            .stroke(.white.opacity(0.45), lineWidth: 1)
                    )
            )
            .shadow(color: .black.opacity(0.1), radius: 10, y: 6)

            Image(systemName: "chevron.forward")
                .font(.system(size: 14, weight: .black))
                .foregroundStyle(.black.opacity(0.62))
                .padding(18)
        }
    }
}

private struct TripPlannerCountryList: View {
    let countries: [Country]
    let selectedIds: Set<String>
    let bucketIds: Set<String>
    let sharedIds: Set<String>
    let onTap: (String) -> Void

    var body: some View {
        LazyVStack(spacing: 10) {
            ForEach(countries) { country in
                Button {
                    onTap(country.id)
                } label: {
                    HStack(spacing: 12) {
                        Text(country.flagEmoji)
                            .font(.title3)

                        VStack(alignment: .leading, spacing: 4) {
                            Text(country.localizedDisplayName)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.black)

                            HStack(spacing: 6) {
                                if bucketIds.contains(country.id) {
                                    TripPlannerBadge(text: String(localized: "planning.list_kind.bucket.short"))
                                }

                                if sharedIds.contains(country.id) {
                                    TripPlannerBadge(text: String(localized: "trip_planner.shared"))
                                }
                            }
                        }

                        Spacer()

                        Image(systemName: selectedIds.contains(country.id) ? "checkmark.circle.fill" : "plus.circle")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(.black)
                    }
                    .padding(14)
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(Color.white.opacity(selectedIds.contains(country.id) ? 0.9 : 0.72))
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }
}

private struct TripPlannerFriendRow: View {
    let profile: Profile
    let isSelected: Bool
    let displayName: String
    var mutualBucketCount: Int? = nil

    var body: some View {
        HStack(spacing: 12) {
            TripPlannerAvatarView(
                name: displayName,
                username: profile.username,
                avatarURL: profile.avatarUrl,
                size: 48
            )

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(displayName)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.black)
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    if let mutualBucketCount {
                        Text(String(format: String(localized: "trip_planner.friends.mutual_count_format"), locale: AppDisplayLocale.current, mutualBucketCount))
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.black.opacity(0.62))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                Capsule()
                                    .fill(Color.black.opacity(0.07))
                            )
                    }
                }

                Text("@\(profile.username)")
                    .font(.caption)
                    .foregroundStyle(.black.opacity(0.62))
            }

            Spacer()

            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.black)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white.opacity(isSelected ? 0.9 : 0.72))
        )
    }
}

private struct TripPlannerSelectedFriendCard: View {
    let friend: TripPlannerFriendSnapshot

    var body: some View {
        HStack(spacing: 12) {
            TripPlannerAvatarView(
                name: friend.displayName,
                username: friend.username,
                avatarURL: friend.avatarURL,
                size: 48
            )

            VStack(alignment: .leading, spacing: 4) {
                Text(friend.displayName)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.black)

                Text("@\(friend.username)")
                    .font(.caption)
                    .foregroundStyle(.black.opacity(0.62))
            }

            Spacer()
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white.opacity(0.78))
        )
    }
}

private struct TripPlannerTravelerChip: Identifiable {
    let id: String
    let name: String
    let username: String
    let avatarURL: String?
}

private struct TripPlannerTravelerChipGrid: View {
    let travelers: [TripPlannerTravelerChip]

    var body: some View {
        LazyVGrid(
            columns: [
                GridItem(.adaptive(minimum: 132), spacing: 10, alignment: .leading)
            ],
            alignment: .leading,
            spacing: 10
        ) {
            ForEach(travelers) { traveler in
                HStack(spacing: 10) {
                    TripPlannerAvatarView(
                        name: traveler.name,
                        username: traveler.username,
                        avatarURL: traveler.avatarURL,
                        size: 34
                    )

                    Text(traveler.name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.black)
                        .lineLimit(1)

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.white.opacity(0.8))
                )
            }
        }
    }
}

private struct TripPlannerAvatarStack: View {
    let travelers: [TripPlannerTravelerChip]

    var body: some View {
        HStack(spacing: -10) {
            ForEach(Array(travelers.prefix(5).enumerated()), id: \.element.id) { index, traveler in
                TripPlannerAvatarView(
                    name: traveler.name,
                    username: traveler.username,
                    avatarURL: traveler.avatarURL,
                    size: 36
                )
                .overlay(
                    Circle()
                        .stroke(Color(red: 0.97, green: 0.94, blue: 0.88), lineWidth: 2)
                )
                .zIndex(Double(travelers.count - index))
            }

            if travelers.count > 5 {
                Text("+\(travelers.count - 5)")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.black.opacity(0.7))
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(Color.white.opacity(0.86)))
                    .overlay(Circle().stroke(Color(red: 0.97, green: 0.94, blue: 0.88), lineWidth: 2))
                    .padding(.leading, 6)
            }
        }
    }
}

private struct TripPlannerTravelerNameList: View {
    let travelers: [TripPlannerTravelerChip]

    private var firstNamesText: String {
        travelers
            .map { traveler in
                let trimmed = traveler.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return traveler.username }
                return trimmed.split(separator: " ").first.map(String.init) ?? trimmed
            }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: ", ")
    }

    var body: some View {
        if !firstNamesText.isEmpty {
            Text(firstNamesText)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.black.opacity(0.82))
                .lineLimit(1)
                .multilineTextAlignment(.leading)
                .frame(maxHeight: .infinity, alignment: .center)
        }
    }
}

private struct TripPlannerAvatarView: View {
    let name: String
    let username: String
    let avatarURL: String?
    let size: CGFloat
    @State private var avatarLoadStart = Date().timeIntervalSinceReferenceDate

    private var initials: String {
        let source = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? username : name
        let parts = source.split(separator: " ").prefix(2)
        let letters = parts.compactMap { $0.first }.map { String($0) }.joined()
        return letters.isEmpty ? "?" : letters.uppercased()
    }

    var body: some View {
        Group {
            if let avatarURL, !avatarURL.isEmpty, let url = URL(string: avatarURL) {
                LazyImage(url: url) { state in
                    if let image = state.image {
                        image
                            .resizable()
                            .scaledToFill()
                            .onAppear {
                                TripPlannerDebugLog.message(
                                    "Avatar image.success username=@\(username) duration=\(TripPlannerDebugLog.durationText(since: avatarLoadStart)) url=\(avatarURL)"
                                )
                            }
                    } else {
                        fallbackAvatar
                            .onAppear {
                                if let error = state.error {
                                    TripPlannerDebugLog.message(
                                        "Avatar image.failure username=@\(username) duration=\(TripPlannerDebugLog.durationText(since: avatarLoadStart)) url=\(avatarURL) error=\(String(describing: error))"
                                    )
                                } else {
                                    TripPlannerDebugLog.message(
                                        "Avatar image.loading_placeholder username=@\(username) duration=\(TripPlannerDebugLog.durationText(since: avatarLoadStart)) url=\(avatarURL)"
                                    )
                                }
                        }
                    }
                }
                .id(avatarURL)
            } else {
                fallbackAvatar
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(
            Circle()
                .stroke(.white.opacity(0.5), lineWidth: 1)
        )
        .onAppear {
            avatarLoadStart = Date().timeIntervalSinceReferenceDate
            if let avatarURL, !avatarURL.isEmpty {
                TripPlannerDebugLog.message("Avatar view.appear username=@\(username) url=\(avatarURL)")
            } else {
                TripPlannerDebugLog.message("Avatar view.fallback username=@\(username) reason=missing_url")
            }
        }
    }

    private var fallbackAvatar: some View {
        ZStack {
            Circle()
                .fill(Color.black.opacity(0.08))

            Text(initials)
                .font(.system(size: size * 0.32, weight: .bold))
                .foregroundStyle(.black.opacity(0.7))
        }
    }
}

private struct TripPlannerProfileDestinationView: View {
    let userId: UUID

    @StateObject private var socialNav = SocialNavigationController()

    var body: some View {
        ProfileView(userId: userId, showsBackButton: true)
            .environmentObject(socialNav)
            .navigationDestination(for: SocialRoute.self) { route in
                socialDestination(route)
            }
    }

    @ViewBuilder
    private func socialDestination(_ route: SocialRoute) -> some View {
        switch route {
        case .profile(let routeUserId):
            ProfileView(userId: routeUserId, showsBackButton: true)
                .environmentObject(socialNav)
        case .friends(let routeUserId):
            FriendsView(userId: routeUserId, showsBackButton: true)
                .environmentObject(socialNav)
        case .friendRequests:
            FriendRequestsView()
                .environmentObject(socialNav)
        case .country(let country):
            CountryDetailView(country: country)
        }
    }
}

private struct TripPlannerFriendPickerSheet: View {
    @Environment(\.dismiss) private var dismiss

    let friends: [Profile]
    let selectedIds: Set<UUID>
    let displayName: (Profile) -> String
    let mutualBucketCount: (UUID) -> Int
    let onToggle: (UUID) -> Void

    @State private var searchText = ""

    private var filteredFriends: [Profile] {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return friends }

        return friends.filter { friend in
            let name = displayName(friend)
            return name.localizedCaseInsensitiveContains(trimmed)
                || friend.username.localizedCaseInsensitiveContains(trimmed)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                TripPlannerTextInput(
                    title: String(localized: "trip_planner.friends.search_title"),
                    text: $searchText,
                    placeholder: String(localized: "trip_planner.friends.search_placeholder")
                )

                LazyVStack(spacing: 10) {
                    ForEach(filteredFriends) { friend in
                        Button {
                            onToggle(friend.id)
                        } label: {
                            TripPlannerFriendRow(
                                profile: friend,
                                isSelected: selectedIds.contains(friend.id),
                                displayName: displayName(friend),
                                mutualBucketCount: mutualBucketCount(friend.id)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 28)
        }
        .background(
            Theme.pageBackground("travel1")
                .ignoresSafeArea()
        )
        .navigationTitle(String(localized: "trip_planner.travel_friends"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(String(localized: "common.done")) {
                    dismiss()
                }
                .foregroundStyle(.black)
            }
        }
    }
}

private struct TripPlannerCountryPickerSection: Identifiable {
    let title: String
    let countries: [Country]

    var id: String { title }
}

private struct TripPlannerCountryPickerSheet: View {
    @Environment(\.dismiss) private var dismiss

    let title: String
    let sections: [TripPlannerCountryPickerSection]
    let selectedIds: Set<String>
    let bucketIds: Set<String>
    let sharedIds: Set<String>
    let onTap: (String) -> Void

    @State private var searchText = ""

    private var filteredSections: [TripPlannerCountryPickerSection] {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return sections }

        return sections.compactMap { section in
            let filteredCountries = section.countries.filter { country in
                country.localizedSearchableNames.contains {
                    $0.localizedCaseInsensitiveContains(trimmed)
                }
                    || country.id.localizedCaseInsensitiveContains(trimmed)
            }
            guard !filteredCountries.isEmpty else { return nil }
            return TripPlannerCountryPickerSection(title: section.title, countries: filteredCountries)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                TripPlannerTextInput(
                    title: String(localized: "trip_planner.countries.search_title"),
                    text: $searchText,
                    placeholder: String(localized: "trip_planner.countries.search_placeholder")
                )

                ForEach(filteredSections) { section in
                    VStack(alignment: .leading, spacing: 10) {
                        Text(section.title)
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.black)

                        TripPlannerCountryList(
                            countries: section.countries,
                            selectedIds: selectedIds,
                            bucketIds: bucketIds,
                            sharedIds: sharedIds,
                            onTap: onTap
                        )
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 28)
        }
        .background(
            Theme.pageBackground("travel1")
                .ignoresSafeArea()
        )
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(String(localized: "common.done")) {
                    dismiss()
                }
                .foregroundStyle(.black)
            }
        }
    }
}

private struct TripPlannerChipItem: Identifiable, Hashable {
    let id: String
    let title: String
    let isSelected: Bool
}

private enum TripPlannerCountryLookup {
    private static let cachedCountries: [Country] = CountryAPI.loadCachedCountries() ?? []
    private static let cachedCountriesByID = Dictionary(uniqueKeysWithValues: cachedCountries.map { ($0.id.uppercased(), $0) })

    static func countries(for ids: [String]) -> [Country] {
        ids.map { id in
            let normalizedID = id.uppercased()
            if let country = cachedCountriesByID[normalizedID] {
                return country
            }

            return Country(
                iso2: normalizedID,
                name: CountrySelectionFormatter.localizedName(for: normalizedID),
                score: nil
            )
        }
    }
}

private struct TripPlannerCountryCurrencyContext {
    let codesByCountryID: [String: String]
    let localCurrencyCodes: [String]

    static func make(countryIds: [String], preferredCountries: [Country] = []) -> TripPlannerCountryCurrencyContext {
        var currencyCodes: [String: String] = [:]

        for country in preferredCountries {
            if let currencyCode = TripPlannerCountryCurrencyLookup.currencyCode(for: country) {
                currencyCodes[country.id.uppercased()] = currencyCode
            }
        }

        let unresolvedIds = countryIds.filter { currencyCodes[$0.uppercased()] == nil }
        for country in TripPlannerCountryLookup.countries(for: unresolvedIds) {
            if let currencyCode = TripPlannerCountryCurrencyLookup.currencyCode(for: country) {
                currencyCodes[country.id.uppercased()] = currencyCode
            }
        }

        for countryId in countryIds {
            let normalizedID = countryId.uppercased()
            if currencyCodes[normalizedID] == nil,
               let currencyCode = TripPlannerCountryCurrencyLookup.currencyCode(forCountryID: normalizedID) {
                currencyCodes[normalizedID] = currencyCode
            }
        }

        return TripPlannerCountryCurrencyContext(
            codesByCountryID: currencyCodes,
            localCurrencyCodes: uniqueCurrencyCodes(countryIds.compactMap { currencyCodes[$0.uppercased()] })
        )
    }

    private static func uniqueCurrencyCodes(_ codes: [String]) -> [String] {
        var seen = Set<String>()
        return codes.compactMap { rawCode in
            guard let code = AppCurrencyCatalog.normalizedCode(rawCode),
                  seen.insert(code).inserted
            else {
                return nil
            }
            return code
        }
    }
}

private enum TripPlannerCountryCurrencyLookup {
    private static let currencyCodesByCountryID: [String: String] = {
        var result: [String: String] = [:]

        for identifier in Locale.availableIdentifiers {
            let locale = Locale(identifier: identifier)
            guard let regionCode = locale.region?.identifier.uppercased(),
                  result[regionCode] == nil,
                  let currencyCode = AppCurrencyCatalog.normalizedCode(locale.currency?.identifier)
            else {
                continue
            }

            result[regionCode] = currencyCode
        }

        return result
    }()

    static func currencyCode(for country: Country) -> String? {
        country.currencyCode ?? currencyCode(forCountryID: country.id)
    }

    static func currencyCode(forCountryID countryID: String) -> String? {
        currencyCodesByCountryID[countryID.uppercased()]
    }
}

private struct TripPlannerCountryNavigationGrid: View {
    let countries: [Country]
    let onOpenCountry: (Country) -> Void

    private let columns = [
        GridItem(.flexible(), spacing: 8),
        GridItem(.flexible(), spacing: 8)
    ]

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
            ForEach(countries) { country in
                Button {
                    onOpenCountry(country)
                } label: {
                    HStack(spacing: 8) {
                        Text("\(country.flagEmoji) \(country.localizedDisplayName)")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.black)
                            .multilineTextAlignment(.leading)
                            .lineLimit(2)

                        Spacer(minLength: 0)

                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.black.opacity(0.5))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.white.opacity(0.78))
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }
}

private struct TripPlannerSavedTripCountryPreview: View {
    let countryIds: [String]
    private let previewCountries: [Country]

    init(countryIds: [String]) {
        self.countryIds = countryIds
        self.previewCountries = Array(TripPlannerCountryLookup.countries(for: countryIds).prefix(6))
    }

    private var remainingCount: Int {
        max(countryIds.count - previewCountries.count, 0)
    }

    private let columns = [
        GridItem(.flexible(), spacing: 8),
        GridItem(.flexible(), spacing: 8)
    ]

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
            ForEach(previewCountries) { country in
                HStack(spacing: 7) {
                    Text("\(country.flagEmoji) \(country.localizedDisplayName)")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.black)
                        .multilineTextAlignment(.leading)
                        .lineLimit(2)

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.white.opacity(0.78))
                )
            }

            if remainingCount > 0 {
                HStack(spacing: 7) {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .bold))

                    Text("\(remainingCount) more")
                        .font(.system(size: 13, weight: .bold))
                }
                .foregroundStyle(.black.opacity(0.68))
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.white.opacity(0.58))
                )
            }
        }
    }
}

private struct TripPlannerChipGrid: View {
    let items: [TripPlannerChipItem]
    let onTap: (TripPlannerChipItem) -> Void

    private let columns = [
        GridItem(.flexible(), spacing: 8),
        GridItem(.flexible(), spacing: 8)
    ]

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
            ForEach(items) { item in
                Button {
                    onTap(item)
                } label: {
                    HStack(spacing: 8) {
                        Text(item.title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.black)
                            .multilineTextAlignment(.leading)

                        Spacer(minLength: 0)

                        if item.isSelected {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 15, weight: .bold))
                                .foregroundStyle(.black)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.white.opacity(item.isSelected ? 0.95 : 0.78))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(item.isSelected ? Color.black.opacity(0.22) : Color.clear, lineWidth: 1.4)
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }
}

private struct TripPlannerBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption2.weight(.bold))
            .foregroundStyle(.black.opacity(0.72))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(Color.black.opacity(0.08))
            )
    }
}

private struct TripPlannerInfoCard: View {
    let text: String
    let systemImage: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(.black.opacity(0.7))
                .padding(.top, 1)

            Text(text)
                .font(.system(size: 14))
                .foregroundStyle(.black.opacity(0.74))
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white.opacity(0.68))
        )
    }
}

private struct TripPlannerTextInput: View {
    let title: String
    @Binding var text: String
    let placeholder: String
    var axis: Axis = .horizontal

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.black.opacity(0.72))

            Group {
                if axis == .vertical {
                    TextField(placeholder, text: $text, axis: .vertical)
                        .lineLimit(4...8)
                } else {
                    TextField(placeholder, text: $text)
                        .lineLimit(1)
                }
            }
            .textFieldStyle(.plain)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.white.opacity(0.78))
            )
            .foregroundStyle(.black)
        }
    }
}

private struct TripPlannerCurrencyInput: View {
    let title: String
    let currencyCode: String
    var currencySelection: Binding<String>? = nil
    var suggestedCurrencyCodes: [String?] = []
    @Binding var text: String
    let placeholder: String
    @State private var loggedSuggestionSignature: String?

    private var decimalSeparator: String {
        Locale.current.decimalSeparator ?? "."
    }

    private var normalizedSuggestedCurrencyCodes: [String] {
        var seen = Set<String>()
        return suggestedCurrencyCodes.compactMap { rawCode in
            guard let code = AppCurrencyCatalog.normalizedCode(rawCode),
                  seen.insert(code).inserted
            else {
                return nil
            }
            return code
        }
    }

    private var regularCurrencyCodes: [String] {
        let suggestedCodes = Set(normalizedSuggestedCurrencyCodes)
        return AppCurrencyCatalog.supportedCodes.filter { !suggestedCodes.contains($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.black.opacity(0.72))

            HStack(spacing: 8) {
                if let currencySelection {
                    Menu {
                        if !normalizedSuggestedCurrencyCodes.isEmpty {
                            Section(String(localized: "common.suggested")) {
                                ForEach(normalizedSuggestedCurrencyCodes, id: \.self) { code in
                                    currencyMenuButton(code: code, currencySelection: currencySelection)
                                }
                            }

                            Divider()
                        }

                        ForEach(regularCurrencyCodes, id: \.self) { code in
                            currencyMenuButton(code: code, currencySelection: currencySelection)
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .bold))
                            Text("\(currencyCode) \(AppCurrencyCatalog.symbol(for: currencyCode))")
                                .font(.system(size: 18, weight: .semibold))
                        }
                        .foregroundStyle(.black)
                        .padding(8)
                        .background(Color.black.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                        .accessibilityLabel("Selected currency: \(AppCurrencyCatalog.displayName(for: currencyCode)), \(currencyCode)")
                    }
                    .buttonStyle(.plain)
                } else {
                    Text("\(currencyCode) \(AppCurrencyCatalog.symbol(for: currencyCode))")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.black)
                }

                TextField(placeholder, text: $text)
                    .keyboardType(.decimalPad)
                    .textFieldStyle(.plain)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onChange(of: text) { _, newValue in
                        let sanitized = sanitizedCurrencyText(from: newValue)
                        if sanitized != newValue {
                            text = sanitized
                        }
                    }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.white.opacity(0.78))
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(AppCurrencyCatalog.displayName(for: currencyCode))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.black.opacity(0.65))
        }
        .onAppear {
            logSuggestedCurrenciesIfNeeded(context: "appear")
        }
        .onChange(of: normalizedSuggestedCurrencyCodes) { _, _ in
            logSuggestedCurrenciesIfNeeded(context: "change")
        }
    }

    private func currencyMenuButton(code: String, currencySelection: Binding<String>) -> some View {
        Button("\(code) \(AppCurrencyCatalog.symbol(for: code)) • \(AppCurrencyCatalog.displayName(for: code))") {
            currencySelection.wrappedValue = code
        }
    }

    private func sanitizedCurrencyText(from rawValue: String) -> String {
        var result = ""
        var hasDecimalSeparator = false
        var fractionalDigitCount = 0

        for character in rawValue {
            if character.isNumber {
                if hasDecimalSeparator {
                    guard fractionalDigitCount < AppCurrencyCatalog.minorUnitDigits(for: currencyCode) else { continue }
                    fractionalDigitCount += 1
                }
                result.append(character)
                continue
            }

            if String(character) == decimalSeparator, !hasDecimalSeparator {
                hasDecimalSeparator = true
                result.append(character)
            }
        }

        return result
    }

    private func logSuggestedCurrenciesIfNeeded(context: String) {
        let normalized = normalizedSuggestedCurrencyCodes
        let raw = suggestedCurrencyCodes.map { $0 ?? "nil" }
        let signature = "\(title)|\(currencyCode)|\(normalized.joined(separator: ","))|\(raw.joined(separator: ","))"
        guard loggedSuggestionSignature != signature else { return }
        loggedSuggestionSignature = signature
        TripPlannerDebugLog.probe(
            "TripPlannerCurrencyInput.suggestions",
            "context=\(context) title=\(title) current=\(currencyCode) normalized=\(normalized.joined(separator: ",")) raw=\(raw.joined(separator: ","))"
        )
    }
}

private enum TripPlannerAvailabilityTheme {
    static let gold = Color(red: 0.91, green: 0.80, blue: 0.38)
    static let goldDeep = Color(red: 0.66, green: 0.48, blue: 0.12)
    static let ink = Color(red: 0.24, green: 0.18, blue: 0.10)

    private static let palette: [Color] = [
        Color(red: 0.82, green: 0.46, blue: 0.36),
        Color(red: 0.30, green: 0.56, blue: 0.78),
        Color(red: 0.52, green: 0.66, blue: 0.34),
        Color(red: 0.74, green: 0.56, blue: 0.78),
        Color(red: 0.88, green: 0.68, blue: 0.30),
        Color(red: 0.31, green: 0.63, blue: 0.57),
        Color(red: 0.66, green: 0.48, blue: 0.78),
        Color(red: 0.85, green: 0.38, blue: 0.56),
        Color(red: 0.38, green: 0.68, blue: 0.45),
        Color(red: 0.92, green: 0.55, blue: 0.24),
        Color(red: 0.42, green: 0.50, blue: 0.84),
        Color(red: 0.72, green: 0.64, blue: 0.28)
    ]

    static func colors(for participants: [TripPlannerAvailabilityParticipant]) -> [String: Color] {
        Dictionary(uniqueKeysWithValues: participants.enumerated().map { index, participant in
            (participant.id, color(at: index))
        })
    }

    static func color(at index: Int) -> Color {
        guard index >= palette.count else {
            return palette[index]
        }

        let hue = (Double(index) * 0.61803398875).truncatingRemainder(dividingBy: 1)
        return Color(hue: hue, saturation: 0.58, brightness: 0.78)
    }
}

private enum TripPlannerAvailabilityCalculator {
    static func overlaps(for trip: TripPlannerTrip, proposals: [TripPlannerAvailabilityProposal]? = nil) -> [TripPlannerAvailabilityOverlap] {
        let currentUserId = SupabaseManager.shared.currentUserId
        let proposals = proposals ?? trip.normalizedAvailabilityProposals(currentUserId: currentUserId)
        let participants = trip.availabilityParticipants(currentUserId: currentUserId)
        guard participants.count > 1 else { return [] }

        let grouped = participants.map { participant in
            proposals
                .filter { $0.participantId == participant.id }
                .map { interval(for: $0) }
        }

        guard grouped.allSatisfy({ !$0.isEmpty }) else { return [] }

        let normalized = grouped.map(merge(_:))
        let exactCounts = participants.reduce(into: [String: Int]()) { partial, participant in
            partial[participant.id] = proposals.filter {
                $0.participantId == participant.id && $0.kind == .exactDates
            }.count
        }

        var matches: [TripPlannerAvailabilityOverlap] = []
        let first = normalized[0]
        for baseInterval in first {
            var intersections = [baseInterval]
            for other in normalized.dropFirst() {
                intersections = intersections.flatMap { current in
                    other.compactMap { candidate in
                        intersect(current, candidate)
                    }
                }
                if intersections.isEmpty { break }
            }

            for result in intersections {
                let exactCount = participants.reduce(into: 0) { count, participant in
                    let hasExactMatch = proposals.contains { proposal in
                        proposal.participantId == participant.id
                            && proposal.kind == .exactDates
                            && interval(for: proposal).intersects(result)
                    }
                    if hasExactMatch {
                        count += 1
                    } else if exactCounts[participant.id] == 0 {
                        count += 1
                    }
                }

                matches.append(
                    TripPlannerAvailabilityOverlap(
                        startDate: result.start,
                        endDate: result.end,
                        exactParticipantCount: exactCount,
                        totalParticipantCount: participants.count
                    )
                )
            }
        }

        return merge(matches)
            .sorted {
                if $0.exactParticipantCount == $1.exactParticipantCount {
                    return $0.startDate < $1.startDate
                }
                return $0.exactParticipantCount > $1.exactParticipantCount
            }
    }

    static func visibleMonths(for trip: TripPlannerTrip) -> [Date] {
        let calendar = Calendar.current
        let dates = trip.availability.flatMap { [$0.startDate, $0.endDate] } + [trip.startDate, trip.endDate].compactMap { $0 }
        let anchor = dates.min() ?? Date()
        let start = startOfMonth(for: anchor)
        return (0..<6).compactMap { calendar.date(byAdding: .month, value: $0, to: start) }
    }

    static func primaryDisplayMonth(for trip: TripPlannerTrip) -> Date? {
        if let overlap = overlaps(for: trip).first {
            return startOfMonth(for: overlap.startDate)
        }

        if let startDate = trip.startDate {
            return startOfMonth(for: startDate)
        }

        if let proposal = trip.availability.sorted(by: { lhs, rhs in
            if lhs.kind == rhs.kind {
                return lhs.startDate < rhs.startDate
            }
            return lhs.kind == .exactDates
        }).first {
            return startOfMonth(for: proposal.startDate)
        }

        return nil
    }

    static func label(for proposal: TripPlannerAvailabilityProposal) -> String {
        switch proposal.kind {
        case .exactDates:
            return String(format: String(localized: "trip_planner.availability.label_exact_format"), locale: AppDisplayLocale.current, TripPlannerDateFormatter.rangeText(start: proposal.startDate, end: proposal.endDate) ?? String(localized: "trip_planner.availability.label_dates"))
        case .flexibleMonth:
            return String(format: String(localized: "trip_planner.availability.label_flexible_format"), locale: AppDisplayLocale.current, monthTitle(for: proposal.startDate))
        }
    }

    static func monthLabel(for month: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = AppDisplayLocale.current
        formatter.setLocalizedDateFormatFromTemplate("MMM")
        return formatter.string(from: month)
    }

    static func monthTitle(for month: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = AppDisplayLocale.current
        formatter.setLocalizedDateFormatFromTemplate("MMMM yyyy")
        return formatter.string(from: month)
    }

    static func weekdaySymbols() -> [String] {
        let formatter = DateFormatter()
        formatter.locale = AppDisplayLocale.current
        return formatter.shortStandaloneWeekdaySymbols
    }

    static func startOfMonth(for date: Date) -> Date {
        let calendar = Calendar.current
        let components = calendar.dateComponents([.year, .month], from: date)
        return calendar.date(from: components) ?? date
    }

    static func endOfMonth(for date: Date) -> Date {
        let calendar = Calendar.current
        let start = startOfMonth(for: date)
        return calendar.date(byAdding: .month, value: 1, to: start) ?? start
    }

    static func intersectsMonth(_ proposal: TripPlannerAvailabilityProposal, month: Date) -> Bool {
        interval(for: proposal).intersects(DateInterval(start: startOfMonth(for: month), end: endOfMonth(for: month)))
    }

    static func rangeIntersectsMonth(start: Date?, end: Date?, month: Date) -> Bool {
        guard let start, let end else { return false }
        return DateInterval(start: start, end: Calendar.current.date(byAdding: .day, value: 1, to: end) ?? end).intersects(
            DateInterval(start: startOfMonth(for: month), end: endOfMonth(for: month))
        )
    }

    static func includes(date: Date, in proposal: TripPlannerAvailabilityProposal) -> Bool {
        includes(date: date, start: proposal.startDate, end: proposal.endDate)
    }

    static func includes(date: Date, start: Date?, end: Date?) -> Bool {
        guard let start, let end else { return false }
        let calendar = Calendar.current
        let normalizedDate = calendar.startOfDay(for: date)
        let normalizedStart = calendar.startOfDay(for: start)
        let normalizedEnd = calendar.startOfDay(for: end)
        return normalizedDate >= normalizedStart && normalizedDate <= normalizedEnd
    }

    static func daySlots(for month: Date) -> [Date?] {
        let calendar = Calendar.current
        let monthStart = startOfMonth(for: month)
        guard let monthRange = calendar.range(of: .day, in: .month, for: monthStart) else { return [] }

        let firstWeekday = calendar.component(.weekday, from: monthStart)
        let leadingPadding = (firstWeekday - calendar.firstWeekday + 7) % 7

        var slots: [Date?] = Array(repeating: nil, count: leadingPadding)
        for day in monthRange {
            if let date = calendar.date(byAdding: .day, value: day - 1, to: monthStart) {
                slots.append(date)
            }
        }

        while slots.count % 7 != 0 {
            slots.append(nil)
        }

        return slots
    }

    nonisolated private static func merge(_ intervals: [DateInterval]) -> [DateInterval] {
        let sorted = intervals.sorted { $0.start < $1.start }
        var result: [DateInterval] = []

        for interval in sorted {
            guard let last = result.last else {
                result.append(interval)
                continue
            }

            if last.intersects(interval) || Calendar.current.isDate(last.end, inSameDayAs: interval.start) {
                let merged = DateInterval(start: last.start, end: max(last.end, interval.end))
                result[result.count - 1] = merged
            } else {
                result.append(interval)
            }
        }

        return result
    }

    private static func interval(for proposal: TripPlannerAvailabilityProposal) -> DateInterval {
        DateInterval(
            start: proposal.startDate,
            end: Calendar.current.date(byAdding: .day, value: 1, to: proposal.endDate) ?? proposal.endDate
        )
    }

    private static func intersect(_ lhs: DateInterval, _ rhs: DateInterval) -> DateInterval? {
        let start = max(lhs.start, rhs.start)
        let end = min(lhs.end, rhs.end)
        guard start < end else { return nil }
        return DateInterval(start: start, end: end)
    }

    nonisolated private static func merge(_ overlaps: [TripPlannerAvailabilityOverlap]) -> [TripPlannerAvailabilityOverlap] {
        var result: [TripPlannerAvailabilityOverlap] = []

        for overlap in overlaps.sorted(by: { $0.startDate < $1.startDate }) {
            if let last = result.last,
               Calendar.current.isDate(last.startDate, inSameDayAs: overlap.startDate),
               Calendar.current.isDate(last.endDate, inSameDayAs: overlap.endDate),
               last.exactParticipantCount == overlap.exactParticipantCount {
                continue
            }
            result.append(overlap)
        }

        return result
    }
}

private enum TripPlannerDateFormatter {
    static func rangeText(start: Date?, end: Date?) -> String? {
        guard let start, let end else { return nil }
        return TripPlannerCivilDateCoding.rangeText(start: start, end: end)
    }
}

private struct TripPlannerCalendarSheet: UIViewControllerRepresentable {
    let draft: TripPlannerCalendarDraft

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIViewController(context: Context) -> EKEventEditViewController {
        let controller = EKEventEditViewController()
        controller.eventStore = draft.store
        controller.event = draft.event
        controller.editViewDelegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: EKEventEditViewController, context: Context) {}

    final class Coordinator: NSObject, EKEventEditViewDelegate {
        func eventEditViewController(_ controller: EKEventEditViewController, didCompleteWith action: EKEventEditViewAction) {
            controller.dismiss(animated: true)
        }
    }
}
