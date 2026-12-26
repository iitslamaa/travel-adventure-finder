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
import Nuke
import Supabase
import PostgREST

private enum TripPlannerDebugLog {
    nonisolated static func message(_ text: @autoclosure () -> String) {
        #if DEBUG
        guard ProcessInfo.processInfo.arguments.contains("-TravelAFVerbosePerformanceLogging") else { return }
        print("[TripPlanner] \(stamp()) \(text())")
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

    nonisolated static func probe(_ name: String, _ detail: @autoclosure () -> String = "") {
        #if DEBUG
        guard ProcessInfo.processInfo.arguments.contains("-TravelAFVerbosePerformanceLogging") else { return }
        let value = detail()
        let suffix = value.isEmpty ? "" : " \(value)"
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
            let trips = try await syncService.fetchTrips(userId: userId, policy: .networkOnly)
            guard supabase.currentUserId == userId else { return }
            applyPrefetchedTrips(trips, for: userId)
            await refreshExpenseInbox()
            TripPlannerDebugLog.probe(
                "SharedTripInbox.refresh.end",
                "duration=\(TripPlannerDebugLog.durationText(since: start)) fetched=\(trips.count) pending=\(notifications.count)"
            )
        } catch {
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

    var membershipInk: Color {
        switch self {
        case .bucket: return Color(red: 0.48, green: 0.31, blue: 0.09)
        case .visited: return Color(red: 0.13, green: 0.37, blue: 0.23)
        }
    }

    var membershipPaper: Color {
        switch self {
        case .bucket: return Color(red: 0.98, green: 0.92, blue: 0.77)
        case .visited: return Color(red: 0.87, green: 0.94, blue: 0.87)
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

                        Spacer(minLength: 20)
                    }
                    .id("planningListTop")
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, Theme.pageHorizontalInset)
                    .padding(.top, 18)
                    .padding(.bottom, 16)
                }
                .floatingDockViewport()
                .scrollContentBackground(.hidden)
                .background(Color.clear)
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
                                Theme.chromeIconButtonBackground(size: 44)
                                Image(systemName: "chevron.left")
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundStyle(.black)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("common.back"))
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

struct PlanningCountryPickerView: View {
    let kind: PlanningListKind
    let countries: [Country]
    let selectedIds: Set<String>
    let otherSelectedIds: Set<String>
    // Explicit isolation avoids nonisolated(nonsending) closure metadata
    // that older SwiftUI runtimes cannot reflect when creating this sheet.
    let onSave: @MainActor (Set<String>, Set<String>) async -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""
    @State private var sort: CountrySort = .name
    @State private var sortOrder: SortOrder = .ascending
    @State private var draftSelectedIds: Set<String>
    @State private var baselineSelectedIds: Set<String>
    @State private var isSaving = false
    @State private var showSaveError = false

    init(
        kind: PlanningListKind,
        countries: [Country],
        selectedIds: Set<String>,
        otherSelectedIds: Set<String>,
        onSave: @escaping @MainActor (Set<String>, Set<String>) async -> Bool
    ) {
        self.kind = kind
        self.countries = countries
        self.selectedIds = selectedIds
        self.otherSelectedIds = otherSelectedIds
        self.onSave = onSave
        _draftSelectedIds = State(initialValue: selectedIds)
        _baselineSelectedIds = State(initialValue: selectedIds)
    }

    private var hasChanges: Bool {
        !draftSelectedIds.subtracting(baselineSelectedIds).subtracting(selectedIds).isEmpty ||
        !baselineSelectedIds.subtracting(draftSelectedIds).intersection(selectedIds).isEmpty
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
                .disabled(isSaving)
                .accessibilityLabel(Text("common.cancel"))

                DiscoveryControlsView(
                    sort: $sort,
                    sortOrder: $sortOrder
                )
                .frame(maxWidth: .infinity)

                Button {
                    isSaving = true
                    Task { @MainActor in
                        let additions = draftSelectedIds.subtracting(baselineSelectedIds)
                        let removals = baselineSelectedIds.subtracting(draftSelectedIds)
                        let succeeded = await onSave(additions, removals)
                        isSaving = false
                        if succeeded { dismiss() } else { showSaveError = true }
                    }
                } label: {
                    HStack(spacing: 6) {
                        if isSaving { ProgressView().controlSize(.small) }
                        Text("common.save").font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(hasChanges ? .white : Theme.ink.opacity(0.55))
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
                    .background(Capsule().fill(hasChanges ? Theme.ink : Theme.controlPaper))
                }
                .buttonStyle(.plain)
                .disabled(!hasChanges || isSaving)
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
            .environment(\.floatingTabBarInset, 0)
            .environment(\.floatingDockTop, nil)
            .disabled(isSaving)
        }
        .onChange(of: selectedIds) { old, new in
            // Reconcile server refreshes for untouched rows only. Retain edits
            // while a save is in flight or a partial failure is retried.
            let edited = draftSelectedIds.symmetricDifference(baselineSelectedIds)
            for id in old.symmetricDifference(new) where !edited.contains(id) {
                if new.contains(id) {
                    baselineSelectedIds.insert(id)
                    draftSelectedIds.insert(id)
                } else {
                    baselineSelectedIds.remove(id)
                    draftSelectedIds.remove(id)
                }
            }
        }
        .interactiveDismissDisabled(isSaving || hasChanges)
        .alert("common.error", isPresented: $showSaveError) {
            Button("common.done", role: .cancel) {}
        } message: {
            Text("feedback.error")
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
    static let accommodationPlaceholderTitles: Set<String> = {
        let key = "trip_planner.checklist.template.accommodation"
        let localizedTitles = Bundle.main.localizations.compactMap { language -> String? in
            guard let path = Bundle.main.path(forResource: language, ofType: "lproj"),
                  let bundle = Bundle(path: path) else { return nil }
            let value = bundle.localizedString(forKey: key, value: nil, table: nil)
            return value == key ? nil : value
        }
        return Set(localizedTitles + ["Accommodation", accommodationTitle])
    }()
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
    /// Calendar nights covered by this booking, independent of the payment date.
    private(set) var accommodationNightKeys: [String]?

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
        shares: [TripPlannerExpenseShare],
        accommodationNightKeys: [String]? = nil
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
        self.accommodationNightKeys = Self.normalizedAccommodationNights(accommodationNightKeys ?? [], category: category)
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
        case accommodationNightKeys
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
        accommodationNightKeys = Self.normalizedAccommodationNights(
            try container.decodeIfPresent([String].self, forKey: .accommodationNightKeys) ?? [], category: category
        )
    }

    func withAccommodationNights(_ keys: Set<String>) -> TripPlannerExpense {
        var copy = self
        copy.accommodationNightKeys = Self.normalizedAccommodationNights(Array(keys), category: category)
        return copy
    }

    private static func normalizedAccommodationNights(_ keys: [String], category: TripPlannerExpenseCategory) -> [String]? {
        guard category == .accommodation, !keys.isEmpty else { return nil }
        return Array(Set(keys)).sorted()
    }

    /// The original entered currency, independent of the trip reporting currency.
    /// Older non-USD entries stored only the currency code and canonical USD value.
    /// Never save an estimate computed from the current exchange rate as the original receipt.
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

    /// A metadata-only edit must not reprice the expense or discard an older card charge.
    func hasUnchangedEntryPrice(amount: Double?, currencyCode: String, isEmpty: Bool) -> Bool {
        guard currencyCode == (entryCurrencyCode ?? "USD") else { return false }
        if let originalAmount { return amount == originalAmount }
        if entryCurrencyCode == "USD", chargedAmount == nil { return amount == totalAmount }
        return isEmpty
    }

    func restoresMissingReceipt(amount: Double?, currencyCode: String) -> Bool {
        guard let amount, amount.isFinite, amount > 0,
              let entryCurrencyCode, entryCurrencyCode != "USD",
              originalAmount == nil, chargedAmount == nil else { return false }
        return currencyCode == entryCurrencyCode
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

enum TripPlannerAccommodationNights {
    static func key(for date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    static func date(for key: String, calendar: Calendar = .current) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        guard let date = gregorian.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])),
              self.key(for: date, timeZone: calendar.timeZone) == key else { return nil }
        return date
    }

    static func nextDay(_ date: Date, calendar: Calendar = .current) -> Date {
        calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: date)) ?? date
    }

    static func range(from start: Date, to end: Date, calendar: Calendar = .current) -> Set<String> {
        let first = calendar.startOfDay(for: start)
        let last = calendar.startOfDay(for: end)
        guard let count = calendar.dateComponents([.day], from: first, to: last).day,
              count > 0, count <= 3660 else { return [] }
        return Set((0..<count).compactMap { offset in
            calendar.date(byAdding: .day, value: offset, to: first).map { key(for: $0, timeZone: calendar.timeZone) }
        })
    }

    static func preservingConcurrentEdits(baseline: TripPlannerExpense, edited: TripPlannerExpense,
                                          latest: TripPlannerExpense) -> TripPlannerExpense {
        let before = Set(baseline.accommodationNightKeys ?? [])
        let after = Set(edited.accommodationNightKeys ?? [])
        // A dates-only change must retain the latest price, payer, and settlements.
        if edited.withAccommodationNights(before) == baseline, after != before {
            return latest.withAccommodationNights(after)
        }
        if after == before {
            return edited.withAccommodationNights(Set(latest.accommodationNightKeys ?? []))
        }
        return edited
    }

    static func setting(_ nightKey: String, linked: Bool, in keys: Set<String>) -> Set<String> {
        var result = keys
        if linked { result.insert(nightKey) } else { result.remove(nightKey) }
        return result
    }

    static func isEmptyPlaceholder(_ item: TripPlannerChecklistItem, defaultTitles: Set<String>) -> Bool {
        let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return item.category == .accommodation
            && (title.isEmpty || defaultTitles.contains(title))
            && item.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !item.hasLinkedExpenseDetails && item.expenseSourceItemId == nil && !item.isCompleted
    }

    static func applying(_ edits: [UUID: Set<String>], to expenses: [TripPlannerExpense],
                         validKeys: Set<String>? = nil) -> [TripPlannerExpense] {
        expenses.map { expense in
            guard let keys = edits[expense.id] else { return expense }
            return expense.withAccommodationNights(validKeys.map { keys.intersection($0) } ?? keys)
        }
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
    private var localMutationRevision = 0
    private var pendingDeletes = Set<UUID>()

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
        localMutationRevision += 1
        let syncedTrip = trip.preparedForSync(currentUserId: supabase.currentUserId)
        trips.insert(syncedTrip, at: 0)
        persistLocal()

        Task {
            await syncUpsert(syncedTrip, previousTrip: nil)
        }
    }

    func upsert(_ trip: TripPlannerTrip) {
        localMutationRevision += 1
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
        localMutationRevision += 1
        pendingDeletes.insert(id)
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
        localMutationRevision += 1
        pendingDeletes.removeAll()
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
        let revision = localMutationRevision
        TripPlannerDebugLog.message(
            "Refreshing remote trips for \(TripPlannerDebugLog.userLabel(userId)); local count=\(localTrips.count), migrateLocal=\(migrateLocalTrips)"
        )

        do {
            let remoteTrips = try await syncService.fetchTrips(userId: userId, policy: .networkOnly)
            // Never apply a response over a save/delete or account switch that
            // happened during the network request; the write triggers a refresh.
            guard supabase.currentUserId == userId, revision == localMutationRevision else { return }
            try await applyRemoteTrips(
                remoteTrips,
                for: userId,
                localTrips: trips,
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
        guard supabase.currentUserId == userId else { return }
        let revision = localMutationRevision
        let mergedTrips = mergedTrips(local: localTrips, remote: remoteTrips)
            .filter { !pendingDeletes.contains($0.id) }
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

        guard supabase.currentUserId == userId, revision == localMutationRevision else { return }
        if trips != mergedTrips { trips = mergedTrips }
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
            guard supabase.currentUserId == userId else { return }
            trips = mergedTrips(local: trips, remote: remoteTrips).filter { !pendingDeletes.contains($0.id) }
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
            guard supabase.currentUserId == userId else { return }
            pendingDeletes.remove(id)
            NotificationCenter.default.post(name: .sharedTripsUpdated, object: nil)
        } catch {
            // Keep the locally deleted item hidden; a failed write must not
            // resurrect it during a background read.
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

    func plannerExpenseParticipants(preferredCurrentUser: TripPlannerFriendSnapshot?) -> [TripPlannerFriendSnapshot] {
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
            shares: shares,
            accommodationNightKeys: existing?.accommodationNightKeys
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
        guard let detector = TripPlannerLinkDetector.shared else {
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

private enum TripPlannerLinkDetector {
    static let shared = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
}

private struct TripPlannerDetectedLinkList: View {
    let text: String

    private var urls: [URL] {
        text.detectedURLs
    }

    var body: some View {
        let detectedURLs = urls
        if !detectedURLs.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(detectedURLs, id: \.absoluteString) { url in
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
            await refresh()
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
    private struct Entry {
        let trips: [TripPlannerTrip]
        let fetchedAt: Date
    }

    private struct Flight {
        let id: UUID
        let task: Task<[TripPlannerTrip], Error>
    }

    private var entries: [UUID: Entry] = [:]
    private var flights: [UUID: Flight] = [:]

    func fetch(
        for userId: UUID,
        useCache: Bool,
        maxAge: TimeInterval,
        loader: @escaping @MainActor @Sendable () async throws -> [TripPlannerTrip]
    ) async throws -> [TripPlannerTrip] {
        if useCache, let entry = entries[userId],
           Date().timeIntervalSince(entry.fetchedAt) <= maxAge {
            return entry.trips
        }
        if let flight = flights[userId] {
            return try await flight.task.value
        }

        let id = UUID()
        let task = Task<[TripPlannerTrip], Error> {
            defer {
                if flights[userId]?.id == id { flights[userId] = nil }
            }
            let trips = try await loader()
            try Task.checkCancellation()
            // A write may have invalidated this request during the await.
            guard flights[userId]?.id == id else { throw CancellationError() }
            entries[userId] = Entry(trips: trips, fetchedAt: Date())
            return trips
        }
        flights[userId] = Flight(id: id, task: task)
        return try await task.value
    }

    func invalidate(userIds: [UUID]) {
        for userId in userIds {
            entries[userId] = nil
            flights.removeValue(forKey: userId)?.task.cancel()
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
        TripPlannerDebugLog.probe(
            "TripPlannerSyncService.fetchTrips.start",
            "user=\(TripPlannerDebugLog.userLabel(userId)) policy=\(policy)"
        )

        return try await Self.fetchCache.fetch(
            for: userId,
            useCache: policy == .standard,
            maxAge: Self.cacheMaxAge
        ) {
            let networkStart = Date().timeIntervalSinceReferenceDate
            TripPlannerDebugLog.probe(
                "TripPlannerSyncService.fetchTrips.network.start",
                "user=\(TripPlannerDebugLog.userLabel(userId))"
            )
            TripPlannerDebugLog.probe(
                "TripPlannerSyncService.fetchTrips.supabase.execute.before",
                "table=user_trip_plans columns=user_id,trip_id,trip_data user=\(TripPlannerDebugLog.userLabel(userId))"
            )
            let rows: [TripPlannerRemoteTripRow] = try await self.supabase.client
                .from("user_trip_plans")
                .select("user_id,trip_id,trip_data")
                .eq("user_id", value: userId.uuidString)
                .execute()
                .value
            TripPlannerDebugLog.probe(
                "TripPlannerSyncService.fetchTrips.network.rows",
                "rows=\(rows.count) duration=\(TripPlannerDebugLog.durationText(since: networkStart))"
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
                .floatingDockViewport()
                .scrollIndicators(.hidden)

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
            TripPlannerNotificationCenterView { tripID in
                guard let userId = sessionManager.userId else { return false }
                do {
                    // Notifications announce a remote write; do not open a stale
                    // local trip snapshot that could overwrite the new expense.
                    let remoteTrips = try await syncService.fetchTrips(userId: userId, policy: .networkOnly)
                    guard sessionManager.userId == userId,
                          let trip = remoteTrips.first(where: { $0.id == tripID }) else { return false }
                    await store.refresh(using: remoteTrips, userId: userId)
                    inboxTripToOpen = trip
                    showsNotificationCenter = false
                    return true
                } catch {
                    return false
                }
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
        .pageRefresh(scope: sessionManager.userId?.uuidString ?? "guest") {
            hasPreparedUser = true
            preparedUserId = sessionManager.userId
            async let trips: Void = store.loadInitialTripsIfNeeded()
            async let snapshot: Void = loadCurrentUserSnapshot()
            async let inbox: Void = sharedTripInbox.refresh()
            _ = await (trips, snapshot, inbox)
            await preloadTripOwnerProfiles()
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
            tripStore: store,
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
        return RestrictedTerritoryCatalog.regularIDs(intersection)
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

                                    Toggle("trip_planner.stats.add_dates", isOn: $includeDates)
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
                        .padding(.bottom, 24)
                    }
                    .floatingDockViewport()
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
        .pageRefresh {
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
        async let freshCountriesTask = CountryAPI.refreshCountriesIfNeeded(minInterval: 0)
        async let fetchedBucketIdsTask: Set<String>? = {
            guard let userId else { return nil }
            return try? await profileService.fetchBucketListCountries(userId: userId)
        }()
        async let fetchedFriendsTask: [Profile]? = {
            guard let userId else { return nil }
            return try? await friendService.fetchFriends(for: userId, forceRefresh: true)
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
        RestrictedTerritoryCatalog.regularIDs(bucketCountryIds.intersection(friendBucketLists[friendId] ?? [])).count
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

private enum TripPlannerWorkspaceMode {
    case itinerary
    case preparation

    var title: String {
        switch self {
        case .itinerary: return String(localized: "trip_planner.itinerary.title")
        case .preparation: return String(localized: "trip_planner.workspace.preparation")
        }
    }
}

private struct TripPlannerChecklistPresentation {
    let mode: TripPlannerWorkspaceMode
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
    @ObservedObject var tripStore: TripPlannerStore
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
    @State private var checklistPresentation: TripPlannerChecklistPresentation?
    @State private var isShowingChecklistEditor = false
    @State private var selectedCountryForDetail: Country?

    private let profileService = ProfileService(supabase: SupabaseManager.shared)
    private let visaStore = VisaRequirementsStore.shared
    private let scoreWeightsStore = ScoreWeightsStore()

    init(
        tripStore: TripPlannerStore,
        trip: TripPlannerTrip,
        onSave: @escaping (TripPlannerTrip) -> Void,
        onDelete: @escaping (TripPlannerDeleteChoice) -> Void,
        onAddToCalendar: @escaping (TripPlannerTrip) -> Void
    ) {
        self.tripStore = tripStore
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
        let resolvedByID = Dictionary(resolvedFriends.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return trip.friends.map { resolvedByID[$0.id] ?? $0 }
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
        let resolvedByID = Dictionary(resolvedCountries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return trip.countryIds.map { id in
            let country = resolvedByID[id] ?? Country(
                iso2: id,
                name: CountrySelectionFormatter.localizedName(for: id),
                score: nil
            )
            return country.applyingLanguageScore(groupLanguageScoresByCountry[country.id])
        }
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

    // Keep the three frequently edited fields together, without repeating the
    // trip name already displayed in the scrapbook title banner.
    private var tripOverviewSection: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                NavigationLink {
                    TripPlannerDatesDetailPage(
                        tripStore: tripStore,
                        initialTrip: trip,
                        isGroupTrip: isDisplayedGroupTrip,
                        onSave: saveTripChanges,
                        onAddToCalendar: onAddToCalendar
                    )
                } label: {
                    TripPlannerOverviewFieldLabel(
                        title: String(localized: "trip_planner.availability.trip_dates"),
                        systemImage: "calendar"
                    ) {
                        Text(TripPlannerDateFormatter.rangeText(start: trip.startDate, end: trip.endDate)
                             ?? String(localized: "trip_planner.stats.add_dates"))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.ink)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("tripPlanner.overview.dates")

                NavigationLink {
                    TripPlannerDatesDetailPage(
                        tripStore: tripStore, initialTrip: trip, isGroupTrip: isDisplayedGroupTrip,
                        onSave: saveTripChanges, onAddToCalendar: onAddToCalendar
                    )
                } label: {
                    TripPlannerOverviewEditGlyph()
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("common.edit"))
                .accessibilityValue(Text("trip_planner.availability.trip_dates"))
                .accessibilityIdentifier("tripPlanner.overview.editDates")
            }

            TripPlannerOverviewDivider()

            if displayedCountries.isEmpty {
                countryEditorLink {
                    HStack(spacing: 8) {
                        countryOverviewLabel
                        TripPlannerOverviewEditGlyph()
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityIdentifier("tripPlanner.overview.editCountries")
            } else {
                HStack(spacing: 4) {
                    countryOverviewLink
                    countryEditorLink {
                        TripPlannerOverviewEditGlyph()
                    }
                    .accessibilityLabel(Text("common.edit"))
                    .accessibilityValue(Text("trip_planner.countries.title"))
                    .accessibilityIdentifier("tripPlanner.overview.editCountries")
                }
            }

            TripPlannerOverviewDivider()

            HStack(spacing: 4) {
                NavigationLink {
                    TripPlannerFriendsEditorView(
                        tripStore: tripStore, initialTrip: trip, initialTravelers: displayedTravelers,
                        onSave: saveTripChanges
                    )
                } label: {
                    TripPlannerOverviewFieldLabel(
                        title: String(localized: "trip_planner.whos_going.title"),
                        systemImage: "person.2"
                    ) {
                        travelerOverviewValue
                    }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("tripPlanner.overview.travelers")
                .accessibilityValue(displayedTravelers.map(\.displayName).joined(separator: ", "))

                NavigationLink {
                    TripPlannerFriendsEditorView(
                        tripStore: tripStore, initialTrip: trip, initialTravelers: displayedTravelers,
                        initiallyEditing: true, onSave: saveTripChanges
                    )
                } label: {
                    TripPlannerOverviewEditGlyph()
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("common.edit"))
                .accessibilityValue(Text("trip_planner.whos_going.title"))
                .accessibilityIdentifier("tripPlanner.overview.editTravelers")
            }

            if !trip.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                TripPlannerOverviewDivider()
                NavigationLink {
                    TripPlannerBasicsEditorView(trip: trip, onSave: saveTripChanges)
                } label: {
                    HStack(spacing: 8) {
                        TripPlannerOverviewFieldLabel(
                            title: String(localized: "trip_planner.notes"),
                            systemImage: "note.text"
                        ) {
                            Text(trip.notes)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Theme.ink)
                                .lineLimit(2)
                        }
                        TripPlannerOverviewEditGlyph()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("tripPlanner.overview.notes")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Theme.listCardBackground(corner: 24))
    }

    private var countryOverviewLabel: some View {
        TripPlannerOverviewFieldLabel(
            title: String(localized: "trip_planner.countries.title"),
            systemImage: "globe.europe.africa"
        ) {
            if let first = displayedCountries.first {
                HStack(spacing: 5) {
                    Text(first.flagEmoji)
                    Text(first.localizedDisplayName)
                        .lineLimit(1)
                    if displayedCountries.count > 1 {
                        Text("+\(displayedCountries.count - 1)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.ink.opacity(0.68))
                            .fixedSize()
                    }
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.ink)
            } else {
                Text("trip_planner.add_more_countries")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.ink)
            }
        }
    }

    @ViewBuilder
    private var countryOverviewLink: some View {
        if displayedCountries.count == 1, let country = displayedCountries.first {
            Button {
                selectedCountryForDetail = country
            } label: {
                countryOverviewLabel
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("tripPlanner.overview.countries")
        } else {
            NavigationLink {
                TripPlannerOverviewCollectionPage(
                    title: String(localized: "trip_planner.countries.title"),
                    trailing: {
                        countryEditorLink { TripPlannerOverviewHeaderEditGlyph() }
                            .accessibilityLabel(Text("common.edit"))
                    }
                ) {
                    ForEach(displayedCountries) { country in
                        NavigationLink {
                            CountryDetailView(country: country)
                        } label: {
                            HStack(spacing: 10) {
                                Text(country.flagEmoji)
                                    .font(.title3)
                                Text(country.localizedDisplayName)
                                    .font(.subheadline.weight(.semibold))
                                Spacer(minLength: 8)
                                Image(systemName: "chevron.forward")
                                    .font(.caption.weight(.semibold))
                                    .accessibilityHidden(true)
                            }
                            .foregroundStyle(Theme.ink)
                            .padding(14)
                            .background(Theme.controlPaper, in: RoundedRectangle(cornerRadius: 16))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .pageRefresh(scope: trip.id.uuidString) {
                    await tripStore.refresh()
                    adoptLatestTrip(from: tripStore.trips)
                    await loadCountryStats()
                    await loadGroupLanguageScores()
                }
            } label: {
                countryOverviewLabel
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("tripPlanner.overview.countries")
            .accessibilityValue(displayedCountries.map(\.localizedDisplayName).joined(separator: ", "))
        }
    }

    private func countryEditorLink<Content: View>(@ViewBuilder label: () -> Content) -> some View {
        NavigationLink {
            TripPlannerCountriesEditorView(trip: trip, onSave: saveTripChanges)
        } label: {
            label()
        }
        .buttonStyle(.plain)
    }

    private var overviewTravelerNames: String {
        let names = displayedTravelers.map {
            $0.displayName.split(separator: " ").first.map(String.init) ?? $0.displayName
        }
        let formatter = ListFormatter()
        formatter.locale = AppDisplayLocale.current
        return formatter.string(from: names) ?? names.joined(separator: ", ")
    }

    @ViewBuilder
    private var travelerOverviewValue: some View {
        if displayedTravelers.isEmpty {
            Text(isLoadingFriendProfiles
                 ? String(localized: "trip_planner.detail.loading_profiles")
                 : String(localized: "trip_planner.detail.just_you_for_now"))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.ink)
        } else {
            HStack(spacing: 8) {
                TripPlannerAvatarStack(
                    travelers: displayedTravelers.map {
                        TripPlannerTravelerChip(id: $0.id.uuidString, name: $0.displayName,
                                                username: $0.username, avatarURL: $0.avatarURL)
                    },
                    avatarSize: 28,
                    visibleLimit: 4
                )
                if displayedTravelers.count <= 2 {
                    Text(overviewTravelerNames)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                }
            }
        }
    }

    private var itinerarySection: some View {
        Button {
            openChecklistEditor(mode: .itinerary)
        } label: {
            TripPlannerOverviewToolRow(
                title: String(localized: "trip_planner.itinerary.title"),
                systemImage: "map",
                subtitle: TripPlannerDateFormatter.rangeText(start: trip.startDate, end: trip.endDate)
                    ?? String(localized: "trip_planner.stats.add_dates")
            ) {
                EmptyView()
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("tripPlanner.overview.itinerary")
    }

    private var checklistSection: some View {
        Button {
            openChecklistEditor(mode: .preparation)
        } label: {
            TripPlannerChecklistPreviewSection(
                trip: syncedTrip,
                countries: displayedCountries,
                groupVisaNeeds: groupVisaNeeds
            )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("tripPlanner.overview.checklist")
    }

    private var expensesSectionLink: some View {
        let displayedTrip = expenseSyncedTrip
        return NavigationLink {
            TripPlannerExpensesEditorView(
                tripStore: tripStore,
                trip: displayedTrip,
                participants: displayedTravelers,
                currencyCode: effectivePlannerCurrencyCode,
                onSave: saveTripChanges
            )
        } label: {
            TripPlannerExpensesPreviewSection(
                expenses: displayedTrip.expenses,
                currencyCode: effectivePlannerCurrencyCode,
                compact: true
            )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("tripPlanner.overview.expenses")
    }

    private var statsSectionLink: some View {
        NavigationLink {
            TripPlannerTripScoreBreakdownView(
                tripStore: tripStore,
                tripID: trip.id,
                passportPreferences: currentPassportPreferences,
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
            TripPlannerStatsPreviewSection(
                countries: displayedCountries,
                startDate: trip.startDate,
                weights: effectiveScoreWeights,
                preferredMonth: scoreWeightsStore.selectedMonth,
                isGroupTrip: isDisplayedGroupTrip
            )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("tripPlanner.overview.stats")
    }

    private var planningToolsSection: some View {
        VStack(spacing: 0) {
            itinerarySection
            TripPlannerOverviewDivider()
            checklistSection
            TripPlannerOverviewDivider()
            expensesSectionLink
            TripPlannerOverviewDivider()
            statsSectionLink
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Theme.listCardBackground(corner: 24))
    }

    var body: some View {
        ZStack {
            Theme.pageBackground("travel5")
                .ignoresSafeArea()

            VStack(spacing: 0) {
                Theme.titleBanner(trip.title)

                ScrollView {
                    VStack(spacing: 14) {
                        tripOverviewSection
                        planningToolsSection
                    }
                    .padding(.horizontal, Theme.pageHorizontalInset)
                    .padding(.top, 18)
                    .padding(.bottom, 32)
                }
                .floatingDockViewport()
                .scrollIndicators(.hidden)
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .tripPlannerNavigationChrome {
            NavigationLink {
                TripPlannerBasicsEditorView(trip: trip, onDelete: onDelete, onSave: saveTripChanges)
            } label: {
                TripPlannerOverviewHeaderEditGlyph()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("trip_planner.detail.trip_details"))
            .accessibilityHint(Text("common.edit"))
            .accessibilityIdentifier("tripPlanner.overview.editBasics")
        }
        .pageRefresh(scope: trip.id.uuidString) {
            await tripStore.refresh()
            adoptLatestTrip(from: tripStore.trips)
            await loadTravelerProfiles()
            await loadCountryStats()
            await loadGroupLanguageScores()
        }
        .onReceive(tripStore.$trips) { adoptLatestTrip(from: $0) }
        .navigationDestination(isPresented: $isShowingChecklistEditor) {
            if let presentation = checklistPresentation {
                TripPlannerChecklistEditorView(
                    tripStore: tripStore,
                    mode: presentation.mode,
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

    private func adoptLatestTrip(from trips: [TripPlannerTrip]) {
        guard let latest = trips.first(where: { $0.id == trip.id }), latest != trip else { return }
        trip = latest
        ownerSnapshot = latest.effectiveOwnerSnapshot
    }

    private func openChecklistEditor(mode: TripPlannerWorkspaceMode) {
        checklistPresentation = TripPlannerChecklistPresentation(
            mode: mode,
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

        let viewer = sessionManager.userId
        let tripID = trip.id
        let ids = Set(trip.friends.map(\.id) + [viewer, trip.ownerId].compactMap { $0 })
        if currentUserSnapshot == nil {
            currentUserSnapshot = Self.seededCurrentUserSnapshot(profileService: profileService)
        }
        let result = await TripPlannerTravelerScoreContext.fetch(ids: ids)
        guard !Task.isCancelled, trip.id == tripID, sessionManager.userId == viewer,
              ids == Set(trip.friends.map(\.id) + [viewer, trip.ownerId].compactMap { $0 }) else { return }
        travelerProfiles = result.profiles
        travelerPassportPreferences = result.passports
        if let viewer {
            if let person = result.profiles[viewer] { currentUserSnapshot = friendSnapshot(from: person) }
            currentPassportPreferences = result.passports[viewer] ?? .empty
        }
        if let owner = trip.ownerId, owner != viewer {
            if let person = result.profiles[owner] { ownerSnapshot = friendSnapshot(from: person) }
        } else { ownerSnapshot = nil }
        resolvedFriends = trip.friends.map { snapshot in
            result.profiles[snapshot.id].map { friendSnapshot(from: $0) } ?? snapshot
        }
        if let ownerSnapshot, ownerSnapshot != trip.effectiveOwnerSnapshot {
            trip = trip.withOwnerSnapshot(ownerSnapshot)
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
        var countries = CountryAPI.loadCachedCountries(includingRestrictedTerritories: true) ?? []

        if let fresh = await CountryAPI.refreshCountriesIfNeeded(minInterval: 0, includingRestrictedTerritories: true), !fresh.isEmpty {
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
            guard let preferences = travelerPassportPreferences[traveler.id], preferences.effectivePassportCountryCode != nil else { continue }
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
        let ids = displayedCountries.map(\.id)
        let languages = travelerProfiles.values.flatMap(\.languages)
        let scores = await TripPlannerTravelerScoreContext.scores(ids: ids, languages: languages, group: isDisplayedGroupTrip)
        if let scores, !Task.isCancelled, displayedCountries.map(\.id) == ids {
            groupLanguageScoresByCountry = scores
        }

    }
}

private struct TripPlannerOverviewDivider: View {
    var body: some View {
        Rectangle()
            .fill(Theme.ink.opacity(0.12))
            .frame(height: 1 / UIScreen.main.scale)
            .padding(.leading, 37)
            .accessibilityHidden(true)
    }
}

private struct TripPlannerOverviewEditGlyph: View {
    var body: some View {
        Image(systemName: "pencil")
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(Theme.ink.opacity(0.78))
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }
}

private struct TripPlannerOverviewHeaderEditGlyph: View {
    var body: some View {
        ZStack {
            Theme.chromeIconButtonBackground(size: 44)
            Image(systemName: "pencil")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Theme.ink)
        }
    }
}

private struct TripPlannerOverviewFieldLabel<Value: View>: View {
    let title: String
    let systemImage: String
    @ViewBuilder let value: Value

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(Theme.ink.opacity(0.8))
                .frame(width: 27)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.ink.opacity(0.73))
                value
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 7)
        }
        .frame(minHeight: 51)
        .contentShape(Rectangle())
    }
}

private struct TripPlannerOverviewToolRow<Value: View>: View {
    let title: String
    let systemImage: String
    let subtitle: String
    @ViewBuilder let value: Value

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.subheadline.weight(.bold))
                .foregroundStyle(Theme.ink)
            if !subtitle.isEmpty {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(Theme.ink.opacity(0.73))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(Theme.ink)
                .frame(width: 27)
                .accessibilityHidden(true)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 9) {
                    titleBlock
                    value.fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: 5) {
                    titleBlock
                    value
                }
            }

            Image(systemName: "chevron.forward")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.ink.opacity(0.64))
                .accessibilityHidden(true)
        }
        .frame(minHeight: 54)
        .padding(.vertical, 5)
        .contentShape(Rectangle())
    }
}

private struct TripPlannerOverviewCollectionPage<Trailing: View, Content: View>: View {
    let title: String
    @ViewBuilder let trailing: Trailing
    @ViewBuilder let content: Content

    var body: some View {
        ZStack {
            Theme.pageBackground("travel5")
                .ignoresSafeArea()
            VStack(spacing: 0) {
                Theme.titleBanner(title)
                ScrollView {
                    LazyVStack(spacing: 10) {
                        content
                    }
                    .padding(.horizontal, Theme.pageHorizontalInset)
                    .padding(.top, 18)
                    .padding(.bottom, 32)
                }
                .floatingDockViewport()
                .scrollIndicators(.hidden)
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .tripPlannerNavigationChrome { trailing }
    }
}

private struct TripPlannerDatesDetailPage: View {
    @ObservedObject var tripStore: TripPlannerStore
    let initialTrip: TripPlannerTrip
    let isGroupTrip: Bool
    let onSave: (TripPlannerTrip) -> Void
    var onAddToCalendar: ((TripPlannerTrip) -> Void)? = nil

    @State private var draftStart: Date?
    @State private var draftEnd: Date?
    @State private var originalStart: Date?
    @State private var originalEnd: Date?

    init(tripStore: TripPlannerStore, initialTrip: TripPlannerTrip, isGroupTrip: Bool,
         onSave: @escaping (TripPlannerTrip) -> Void,
         onAddToCalendar: ((TripPlannerTrip) -> Void)? = nil) {
        self.tripStore = tripStore
        self.initialTrip = initialTrip
        self.isGroupTrip = isGroupTrip
        self.onSave = onSave
        self.onAddToCalendar = onAddToCalendar
        _draftStart = State(initialValue: initialTrip.startDate)
        _draftEnd = State(initialValue: initialTrip.endDate)
        _originalStart = State(initialValue: initialTrip.startDate)
        _originalEnd = State(initialValue: initialTrip.endDate)
    }

    private var trip: TripPlannerTrip {
        tripStore.trips.first(where: { $0.id == initialTrip.id }) ?? initialTrip
    }

    private var datesChanged: Bool {
        draftStart != originalStart || draftEnd != originalEnd
    }

    // Never discard itinerary entries or linked expenses when shortening a trip.
    private var wouldDiscardPlans: Bool {
        guard datesChanged, let start = draftStart, let end = draftEnd else { return false }
        let calendar = Calendar.current
        let first = calendar.startOfDay(for: start)
        let last = calendar.startOfDay(for: end)
        return trip.dayPlans.contains { plan in
            guard plan.date < first || plan.date > last else { return false }
            return plan.checklistItems.contains { item in
                let placeholder = (item.category == .accommodation && item.title == TripPlannerChecklistTemplates.accommodationTitle)
                    || (item.category == .transportBooking && item.title == TripPlannerChecklistTemplates.transportationTitle)
                return !placeholder || !item.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || item.isCompleted || item.hasLinkedExpenseDetails
            }
        }
    }

    var body: some View {
        TripPlannerOverviewCollectionPage(
            title: String(localized: "trip_planner.availability.trip_dates"),
            trailing: {
                Button(String(localized: "common.save"), action: saveDates)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Theme.ink)
                    .disabled(!datesChanged || draftStart == nil || draftEnd == nil || wouldDiscardPlans)
                    .opacity(datesChanged && !wouldDiscardPlans ? 1 : 0.42)
                    .accessibilityIdentifier("tripPlanner.dates.save")
            }
        ) {
            TripPlannerSectionCard(title: "", subtitle: "") {
                VStack(spacing: 12) {
                    if let start = draftStart, let end = draftEnd {
                        DatePicker("trip_planner.start", selection: Binding(
                            get: { draftStart ?? start },
                            set: { value in
                                draftStart = value
                                if let draftEnd, draftEnd < value { self.draftEnd = value }
                            }
                        ), displayedComponents: .date)
                        .tint(Theme.ink)
                        TripPlannerOverviewDivider()
                        DatePicker("trip_planner.end", selection: Binding(
                            get: { draftEnd ?? end },
                            set: { draftEnd = $0 }
                        ), in: start..., displayedComponents: .date)
                        .tint(Theme.ink)
                        if wouldDiscardPlans {
                            TripPlannerInfoCard(
                                text: String(localized: "trip_planner.dates.preserve_itinerary"),
                                systemImage: "exclamationmark.triangle"
                            )
                        }
                        if datesChanged {
                            Button(String(localized: "common.cancel")) { resetDates() }
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Theme.ink.opacity(0.7))
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                    } else {
                        Button {
                            let start = trip.startDate ?? Date()
                            draftStart = start
                            draftEnd = max(start, trip.endDate ?? start)
                        } label: {
                            Label("trip_planner.stats.add_dates", systemImage: "calendar.badge.plus")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.plain)
                    }
                    if let onAddToCalendar, trip.startDate != nil, trip.endDate != nil, !datesChanged {
                        TripPlannerOverviewDivider()
                        Button {
                            onAddToCalendar(trip)
                        } label: {
                            TripPlannerOverviewToolRow(
                                title: String(localized: "trip_planner.actions.add_to_calendar"),
                                systemImage: "calendar.badge.plus", subtitle: ""
                            ) { EmptyView() }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if isGroupTrip {
                TripPlannerSectionCard(
                    title: String(localized: "trip_planner.availability.title"),
                    subtitle: ""
                ) {
                    TripPlannerInlineAvailabilityEditor(trip: trip, onSave: onSave)
                }
                .accessibilityIdentifier("tripPlanner.overview.availability")
            }
        }
        .pageRefresh(scope: initialTrip.id.uuidString) {
            await tripStore.refresh()
        }
        .onChange(of: trip.startDate) { _, _ in
            if !datesChanged { resetDates() }
        }
        .onChange(of: trip.endDate) { _, _ in
            if !datesChanged { resetDates() }
        }
    }

    private func resetDates() {
        originalStart = trip.startDate
        originalEnd = trip.endDate
        draftStart = trip.startDate
        draftEnd = trip.endDate
    }

    private func saveDates() {
        guard datesChanged, !wouldDiscardPlans, let start = draftStart, let end = draftEnd, start <= end else { return }
        let latest = trip
        let updated = TripPlannerTrip(
            id: latest.id, createdAt: latest.createdAt,
            title: latest.title, notes: latest.notes, startDate: start, endDate: end,
            countryIds: latest.countryIds, countryNames: latest.countryNames,
            friendIds: latest.friendIds, friendNames: latest.friendNames, friends: latest.friends,
            ownerId: latest.ownerId, ownerSnapshot: latest.effectiveOwnerSnapshot,
            plannerCurrencyCode: latest.plannerCurrencyCode,
            availability: latest.availability,
            dayPlans: TripPlannerDayPlanBuilder.syncedDayPlans(
                existingPlans: latest.dayPlans, startDate: start, endDate: end,
                countries: zip(latest.countryIds, latest.countryNames).map { ($0, $1) }
            ),
            overallChecklistItems: latest.overallChecklistItems,
            packingProgressEntries: latest.packingProgressEntries, expenses: latest.expenses
        )
        originalStart = start
        originalEnd = end
        onSave(updated)
    }
}

private struct TripPlannerBasicsEditorView: View {
    @Environment(\.dismiss) private var dismiss

    let trip: TripPlannerTrip
    let onSave: (TripPlannerTrip) -> Void
    let onDelete: ((TripPlannerDeleteChoice) -> Void)?
    @State private var showingDeleteOptions = false
    @State private var pendingDeleteChoice: TripPlannerDeleteChoice?

    @State private var title: String
    @State private var notes: String

    init(trip: TripPlannerTrip, onDelete: ((TripPlannerDeleteChoice) -> Void)? = nil, onSave: @escaping (TripPlannerTrip) -> Void) {
        self.trip = trip
        self.onSave = onSave
        self.onDelete = onDelete
        _title = State(initialValue: trip.title)
        _notes = State(initialValue: trip.notes)

    }

    var body: some View {
        ZStack {
            Theme.pageBackground("travel2")
                .ignoresSafeArea()

            VStack(spacing: 0) {
                Theme.titleBanner(String(localized: "trip_planner.detail.trip_details"))

                ScrollView {
                    VStack(spacing: 14) {
                    TripPlannerSectionCard(
                        title: String(localized: "trip_planner.detail.basics"),
                        subtitle: ""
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
                                TripPlannerDetectedLinkList(text: notes)
                        }
                    }
                    if onDelete != nil {
                        Button(role: .destructive) {
                            showingDeleteOptions = true
                        } label: {
                            Label("trip_planner.actions.delete_trip", systemImage: "trash")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .foregroundStyle(Color(red: 0.64, green: 0.20, blue: 0.16))
                        }
                        .buttonStyle(.plain)
                        .background(Theme.listCardBackground(corner: 20))
                    }
                    }
                    .padding(.horizontal, Theme.pageHorizontalInset)
                    .padding(.top, 18)
                    .padding(.bottom, 32)
                }
                .floatingDockViewport()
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
                        title: title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? trip.title : title.trimmingCharacters(in: .whitespacesAndNewlines),
                        notes: notes.trimmingCharacters(in: .whitespacesAndNewlines),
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
                onDelete?(choice)
                dismiss()
                pendingDeleteChoice = nil
            }

            Button(String(localized: "common.cancel"), role: .cancel) {
                pendingDeleteChoice = nil
            }
        } message: { choice in
            Text(choice.confirmationMessage)
        }
    }
}

private struct TripPlannerFriendsEditorView: View {
    @EnvironmentObject private var sessionManager: SessionManager
    @ObservedObject var tripStore: TripPlannerStore

    let initialTrip: TripPlannerTrip
    let initialTravelers: [TripPlannerFriendSnapshot]
    let onSave: (TripPlannerTrip) -> Void

    @State private var isEditing: Bool
    @State private var originalFriendIds: Set<UUID>
    @State private var selectedFriendIds: Set<UUID>
    @State private var friends: [Profile] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @StateObject private var usernameSearch = TripPlannerUsernameSearchController()

    private let friendService = FriendService()

    init(tripStore: TripPlannerStore, initialTrip: TripPlannerTrip, initialTravelers: [TripPlannerFriendSnapshot],
         initiallyEditing: Bool = false, onSave: @escaping (TripPlannerTrip) -> Void) {
        self.tripStore = tripStore
        self.initialTrip = initialTrip
        self.initialTravelers = initialTravelers
        self.onSave = onSave
        _isEditing = State(initialValue: initiallyEditing)
        _originalFriendIds = State(initialValue: Set(initialTrip.friendIds))
        _selectedFriendIds = State(initialValue: Set(initialTrip.friendIds))
    }

    private var trip: TripPlannerTrip {
        tripStore.trips.first(where: { $0.id == initialTrip.id }) ?? initialTrip
    }

    private var protectedIDs: Set<UUID> {
        Set([sessionManager.userId, trip.ownerId].compactMap { $0 })
    }

    private var knownSnapshots: [UUID: TripPlannerFriendSnapshot] {
        // Saved snapshots remain available even if the friends request fails.
        var snapshots = Dictionary(initialTravelers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for friend in trip.friends { snapshots[friend.id] = friend }
        if let owner = trip.effectiveOwnerSnapshot { snapshots[owner.id] = owner }
        for profile in friends { snapshots[profile.id] = friendSnapshot(profile) }
        return snapshots
    }

    private func snapshot(for id: UUID) -> TripPlannerFriendSnapshot {
        if let snapshot = knownSnapshots[id] { return snapshot }
        let index = trip.friendIds.firstIndex(of: id)
        let name = index.flatMap { trip.friendNames.indices.contains($0) ? trip.friendNames[$0] : nil }
        return TripPlannerFriendSnapshot(
            id: id, displayName: name ?? String(localized: "trip_planner.you"), username: "", avatarURL: nil
        )
    }

    private var currentIDs: [UUID] {
        let roster = isEditing ? selectedFriendIds : Set(trip.friendIds)
        let preferred = [sessionManager.userId, trip.ownerId].compactMap { $0 }
            + trip.friendIds.filter { roster.contains($0) }
            + roster.sorted { $0.uuidString < $1.uuidString }
        var seen = Set<UUID>()
        return preferred.filter { seen.insert($0).inserted }
    }

    private var availableFriends: [TripPlannerFriendSnapshot] {
        knownSnapshots.values.filter {
            !selectedFriendIds.contains($0.id) && !protectedIDs.contains($0.id)
        }.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    private var hasChanges: Bool { selectedFriendIds != originalFriendIds }

    var body: some View {
        TripPlannerOverviewCollectionPage(
            title: String(localized: "trip_planner.whos_going.title"),
            trailing: {
                if isEditing {
                    Button(String(localized: "common.save"), action: save)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                        .disabled(!hasChanges)
                        .opacity(hasChanges ? 1 : 0.42)
                        .accessibilityIdentifier("tripPlanner.travelers.save")
                } else {
                    Button {
                        beginEditing()
                    } label: {
                        TripPlannerOverviewHeaderEditGlyph()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("common.edit"))
                    .accessibilityIdentifier("tripPlanner.travelers.edit")
                }
            }
        ) {
            ForEach(currentIDs, id: \.self) { id in
                travelerRow(snapshot(for: id), removing: true)
            }

            if isEditing {
                Button(String(localized: "common.cancel")) {
                    selectedFriendIds = originalFriendIds
                    stopEditing()
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.ink)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(RoundedRectangle(cornerRadius: 16).fill(Theme.controlPaper))
                .buttonStyle(.plain)

                TripPlannerSectionCard(title: String(localized: "trip_planner.travel_friends"), subtitle: "") {
                    TripPlannerTextInput(
                        title: String(localized: "trip_planner.add_by_username"),
                        text: $usernameSearch.query, placeholder: "@username"
                    )

                    if usernameSearch.isSearching {
                        ProgressView().frame(maxWidth: .infinity)
                    } else if !usernameSearch.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        ForEach(usernameSearch.results.filter {
                            !selectedFriendIds.contains($0.id) && !protectedIDs.contains($0.id)
                        }) { profile in
                            travelerRow(friendSnapshot(profile), removing: false) {
                                friends = mergedProfiles(friends + [profile])
                                selectedFriendIds.insert(profile.id)
                                usernameSearch.reset()
                            }
                        }
                    } else {
                        if isLoading && availableFriends.isEmpty {
                            ProgressView().frame(maxWidth: .infinity)
                        }
                        if let errorMessage {
                            TripPlannerInfoCard(text: errorMessage, systemImage: "exclamationmark.triangle")
                        }
                        if !isLoading && errorMessage == nil && availableFriends.isEmpty {
                            TripPlannerInfoCard(
                                text: String(localized: "trip_planner.friends.none_added_yet"),
                                systemImage: "person.2.slash"
                            )
                        }
                        ForEach(availableFriends) { friend in
                            travelerRow(friend, removing: false) { selectedFriendIds.insert(friend.id) }
                        }
                    }
                }
            }
        }
        .pageRefresh(scope: initialTrip.id.uuidString) {
            await tripStore.refresh()
            if isEditing { await loadFriends() }
        }
        .task(id: isEditing) {
            if isEditing { await loadFriends() }
        }
        .onChange(of: usernameSearch.query) { _, _ in
            usernameSearch.scheduleSearch(excluding: sessionManager.userId)
        }
    }

    private func travelerRow(_ friend: TripPlannerFriendSnapshot, removing: Bool, onAdd: (() -> Void)? = nil) -> some View {
        HStack(spacing: 4) {
            NavigationLink {
                TripPlannerProfileDestinationView(userId: friend.id)
            } label: {
                HStack(spacing: 12) {
                    TripPlannerAvatarView(
                        name: friend.displayName, username: friend.username,
                        avatarURL: friend.avatarURL, size: 44
                    )
                    VStack(alignment: .leading, spacing: 4) {
                        Text(friend.displayName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.ink)
                        if !friend.username.isEmpty {
                            Text("@\(friend.username)")
                                .font(.caption)
                                .foregroundStyle(Theme.ink.opacity(0.65))
                        }
                    }
                    Spacer(minLength: 6)
                    if !isEditing || (removing && protectedIDs.contains(friend.id)) {
                        Image(systemName: "chevron.forward")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.ink.opacity(0.46))
                    }
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("tripPlanner.travelers.profile.\(friend.id.uuidString)")

            if isEditing && !protectedIDs.contains(friend.id) {
                Button {
                    if removing { selectedFriendIds.remove(friend.id) }
                    else { onAdd?() }
                } label: {
                    Image(systemName: removing ? "minus.circle.fill" : "plus.circle.fill")
                        .font(.system(size: 23, weight: .medium))
                        .foregroundStyle(removing ? Color(red: 0.70, green: 0.24, blue: 0.20) : Theme.ink)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(removing ? Text("trip_planner.travelers.remove") : Text("common.add"))
                .accessibilityValue(Text(friend.displayName))
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Theme.controlPaper))
    }

    private func beginEditing() {
        originalFriendIds = Set(trip.friendIds)
        selectedFriendIds = originalFriendIds
        withAnimation(.easeInOut(duration: 0.2)) { isEditing = true }
    }

    private func stopEditing() {
        usernameSearch.reset()
        withAnimation(.easeInOut(duration: 0.2)) { isEditing = false }
    }

    private func save() {
        guard hasChanges else { return }
        let latest = trip
        // Merge only explicit draft additions/removals into the latest synced roster.
        let added = selectedFriendIds.subtracting(originalFriendIds).subtracting(protectedIDs)
        let removed = originalFriendIds.subtracting(selectedFriendIds).subtracting(protectedIDs)
        var orderedIDs = latest.friendIds.filter { !removed.contains($0) }
        for id in added.sorted(by: { $0.uuidString < $1.uuidString }) where !orderedIDs.contains(id) {
            orderedIDs.append(id)
        }
        let selectedFriends = orderedIDs.map(snapshot(for:))
        let validIDs = Set(orderedIDs).union(protectedIDs).map(\.uuidString)
        let availability = latest.normalizedAvailabilityProposals(currentUserId: sessionManager.userId)
            .filter { validIDs.contains($0.participantId) }
        onSave(TripPlannerTrip(
            id: latest.id, createdAt: latest.createdAt,
            title: latest.title, notes: latest.notes,
            startDate: latest.startDate, endDate: latest.endDate,
            countryIds: latest.countryIds, countryNames: latest.countryNames,
            friendIds: orderedIDs, friendNames: selectedFriends.map(\.displayName), friends: selectedFriends,
            ownerId: latest.ownerId, ownerSnapshot: latest.effectiveOwnerSnapshot,
            plannerCurrencyCode: latest.plannerCurrencyCode, availability: availability,
            dayPlans: latest.dayPlans, overallChecklistItems: latest.overallChecklistItems,
            packingProgressEntries: latest.packingProgressEntries, expenses: latest.expenses
        ))
        originalFriendIds = Set(orderedIDs)
        selectedFriendIds = originalFriendIds
        stopEditing()
    }

    @MainActor
    private func loadFriends() async {
        guard !isLoading else { return }
        guard let userId = sessionManager.userId else {
            errorMessage = String(localized: "trip_planner.friends.sign_in_required")
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            let fetched = try await friendService.fetchFriends(for: userId, forceRefresh: true)
            guard !Task.isCancelled, sessionManager.userId == userId else { return }
            friends = mergedProfiles(fetched + friends)
            errorMessage = nil
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = String(localized: "trip_planner.friends.load_error")
        }
    }

    private func mergedProfiles(_ profiles: [Profile]) -> [Profile] {
        var seen = Set<UUID>()
        return profiles.filter { seen.insert($0.id).inserted }
    }

    private func friendSnapshot(_ profile: Profile) -> TripPlannerFriendSnapshot {
        TripPlannerFriendSnapshot(
            id: profile.id, displayName: profile.tripDisplayName,
            username: profile.username, avatarURL: profile.avatarUrl
        )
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
                .floatingDockViewport()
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
            guard !RestrictedTerritoryCatalog.contains(country.id) || selectedCountryIds.contains(country.id) else { return false }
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
            .filter { !selectedIDs.contains($0.id) && !RestrictedTerritoryCatalog.contains($0.id) }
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
                    .floatingDockViewport()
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
        .pageRefresh {
            await loadCountries()
        }
    }

    @MainActor
    private func loadCountries() async {
        if let cached = CountryAPI.loadCachedCountries(), !cached.isEmpty {
            countries = cached
        }

        await loadSharedBucketCountries()

        if let fresh = await CountryAPI.refreshCountriesIfNeeded(minInterval: 0), !fresh.isEmpty {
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

        sharedBucketCountryIds = RestrictedTerritoryCatalog.regularIDs(intersection)
    }

    private func toggle(_ id: String) {
        if selectedCountryIds.contains(id) {
            selectedCountryIds.remove(id)
        } else if !RestrictedTerritoryCatalog.contains(id) {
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
                .floatingDockViewport()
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

private struct TripPlannerPendingReservation: Identifiable {
    let day: TripPlannerDayPlan
    let item: TripPlannerChecklistItem
    var id: UUID { item.expenseSyncKey }

    static func collect(from plans: [TripPlannerDayPlan]) -> [Self] {
        var seen = Set<UUID>()
        return plans.sorted { $0.date < $1.date }.flatMap { plan -> [Self] in
            plan.checklistItems.compactMap { item -> Self? in
                guard [.accommodation, .transportBooking, .attractionTickets, .reservation].contains(item.category),
                      !item.isCompleted else { return nil }
                let placeholder = (item.category == .accommodation && item.title == TripPlannerChecklistTemplates.accommodationTitle)
                    || (item.category == .transportBooking && item.title == TripPlannerChecklistTemplates.transportationTitle)
                guard !placeholder || !item.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || item.hasLinkedExpenseDetails else { return nil }
                guard seen.insert(item.expenseSyncKey).inserted else { return nil }
                return Self(day: plan, item: item)
            }
        }
    }
}

private struct TripPlannerChecklistPreviewSection: View {
    let trip: TripPlannerTrip
    let countries: [Country]
    let groupVisaNeeds: [TripPlannerTravelerVisaNeed]

    private var preparationItems: [TripPlannerChecklistItem] {
        TripPlannerChecklistBuilder.syncedOverallChecklistItems(
            existingItems: trip.overallChecklistItems,
            countries: countries,
            groupVisaNeeds: groupVisaNeeds
        ).filter { $0.category != .packing }
    }

    var body: some View {
        TripPlannerOverviewToolRow(
            title: String(localized: "trip_planner.workspace.preparation"),
            systemImage: "checklist",
            subtitle: preparationItems.isEmpty
                ? String(localized: "trip_planner.checklist.what_to_pack")
                : String(localized: "trip_planner.checklist.preview.tasks_completed")
        ) {
            if !preparationItems.isEmpty {
                Text("\(preparationItems.filter(\.isCompleted).count)/\(preparationItems.count)")
                    .font(.title3.weight(.bold))
                    .monospacedDigit()
                    .foregroundStyle(Theme.ink)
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
                .floatingDockViewport()
                .scrollIndicators(.hidden)
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .tripPlannerNavigationChrome { EmptyView() }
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
    @ObservedObject var tripStore: TripPlannerStore
    @EnvironmentObject private var currencyPreferenceStore: CurrencyPreferenceStore

    let mode: TripPlannerWorkspaceMode
    @State private var trip: TripPlannerTrip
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
    @State private var expandedDayItemID: UUID?
    @State private var accommodationNightEdits: [UUID: Set<String>] = [:]
    @State private var accommodationNightPicker: TripPlannerAccommodationPickerRequest?
    @State private var lastAccommodationUnlink: TripPlannerAccommodationUnlink?
    @State private var showingMonthCalendar = false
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
        tripStore: TripPlannerStore,
        mode: TripPlannerWorkspaceMode,
        trip: TripPlannerTrip,
        initialDay: Date? = nil,
        initialItemID: UUID? = nil,
        actorId: UUID?,
        actorName: String,
        countries: [Country],
        groupVisaNeeds: [TripPlannerTravelerVisaNeed],
        saveAction: TripPlannerTripSaveAction
    ) {
        self.tripStore = tripStore
        self.mode = mode
        _trip = State(initialValue: trip)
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
        let initialOverallItems = TripPlannerChecklistBuilder.syncedOverallChecklistItems(
            existingItems: trip.overallChecklistItems,
            countries: countries,
            groupVisaNeeds: groupVisaNeeds
        )
        _overallItems = State(initialValue: initialOverallItems)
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
        let initialSharedPackingEntries = TripPlannerPackingCodec.decodeEntries(
            from: initialOverallItems.first(where: { $0.category == .packing })?.notes ?? ""
        )
        let initialSelection = initialPlans.first { Calendar.current.isDate($0.date, inSameDayAs: initialDay ?? Date()) }
            ?? initialPlans.first
        let initialSelectedDate = initialSelection?.date ?? trip.startDate ?? Date()
        _selectedMonthPage = State(
            initialValue: TripPlannerAvailabilityCalculator.startOfMonth(for: initialSelectedDate)
        )
        _selectedDayPlanID = State(initialValue: initialSelection?.id)
        _expandedDayItemID = State(initialValue: initialItemID)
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
        let current = currentDraftSnapshot
        switch mode {
        case .itinerary: return current.dayPlans != lastSavedSnapshot.dayPlans || !accommodationNightEdits.isEmpty
        case .preparation:
            return current.overallItems != lastSavedSnapshot.overallItems
                || current.packingProgressEntries != lastSavedSnapshot.packingProgressEntries
        }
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
                Theme.titleBanner(mode.title)

                ScrollView {
                    VStack(spacing: 18) {
                        if mode == .preparation {
                            preparationSection
                            pendingReservationsSection
                            preparationTasksSection
                        } else {
                            itinerarySection
                        }

                    }
                    .padding(.horizontal, Theme.pageHorizontalInset)
                    .padding(.top, 18)
                    .padding(.bottom, 32)
                }
                .floatingDockViewport()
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
        .pageRefresh(scope: trip.id.uuidString) {
            await tripStore.refresh()
            adoptLatestChecklist()
        }
        .onReceive(tripStore.$trips) { adoptLatestChecklist(from: $0) }
        .onChange(of: monthsToDisplay) { _, months in
            guard let firstMonth = months.first else { return }
            if !months.contains(selectedMonthPage) {
                selectedMonthPage = firstMonth
            }
        }
        .onChange(of: selectedDayPlanID) { _, id in
            expandedDayItemID = nil
            showingMonthCalendar = false
            if let day = dayPlans.first(where: { $0.id == id }) {
                selectedMonthPage = TripPlannerAvailabilityCalculator.startOfMonth(for: day.date)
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
        .sheet(item: $accommodationNightPicker) { request in
            TripPlannerAccommodationNightPicker(
                request: request,
                expenses: accommodationExpenses,
                onApply: { expenseID, keys in
                    stageAccommodationNights(expenseID: expenseID, keys: keys)
                    if let index = selectedDayIndex,
                       keys.contains(TripPlannerAccommodationNights.key(for: dayPlans[index].date)) {
                        // Reveal the populated accommodation immediately after linking.
                        expandedDayItemID = accommodationSectionID(for: dayPlans[index])
                    }
                }
            )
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

    private var preparationSection: some View {
        VStack(spacing: 0) {
            NavigationLink {
                TripPlannerVisaChecklistView(
                    overallItems: $overallItems,
                    currencyCode: plannerCurrencyCode,
                    localCurrencyCodes: tripLocalCurrencyCodes,
                    actorId: actorId,
                    actorName: actorName
                )
            } label: {
                TripPlannerOverviewToolRow(
                    title: String(localized: "trip_planner.checklist.visas"),
                    systemImage: "globe",
                    subtitle: visaItems.isEmpty
                        ? String(localized: "trip_planner.checklist.no_visa_prep_now")
                        : String(localized: "trip_planner.checklist.preview.tasks_completed")
                ) {
                    if !visaItems.isEmpty {
                        Text("\(visaItems.filter(\.isCompleted).count)/\(visaItems.count)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.ink)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("tripPlanner.preparation.visas")

            if packingItemIndex != nil {
                TripPlannerOverviewDivider()
                Button {
                    openPackingList()
                } label: {
                    TripPlannerOverviewToolRow(
                        title: String(localized: "trip_planner.checklist.what_to_pack"),
                        systemImage: "suitcase.rolling",
                        subtitle: String(localized: "trip_planner.checklist.packing_subtitle")
                    ) { EmptyView() }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("tripPlanner.preparation.packing")
            }

            TripPlannerOverviewDivider()
            NavigationLink {
                TripPlannerAppsToDownloadView(guides: rideAppGuides)
            } label: {
                TripPlannerOverviewToolRow(
                    title: String(localized: "trip_planner.apps_to_download.title"),
                    systemImage: "apps.iphone",
                    subtitle: rideAppSummary
                ) { EmptyView() }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("tripPlanner.preparation.apps")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Theme.listCardBackground(corner: 24))
    }

    @ViewBuilder
    private var pendingReservationsSection: some View {
        let pending = TripPlannerPendingReservation.collect(from: tripStore.trips.first(where: { $0.id == trip.id })?.dayPlans ?? dayPlans)
        if !pending.isEmpty {
            TripPlannerSectionCard(
                title: String(localized: "trip_planner.workspace.reservations"),
                subtitle: ""
            ) {
                VStack(spacing: 0) {
                    ForEach(pending) { reservation in
                        NavigationLink {
                            TripPlannerChecklistEditorView(
                                tripStore: tripStore, mode: .itinerary, trip: trip,
                                initialDay: reservation.day.date, initialItemID: reservation.item.id,
                                actorId: actorId, actorName: actorName,
                                countries: countries, groupVisaNeeds: groupVisaNeeds,
                                saveAction: saveAction
                            )
                        } label: {
                            TripPlannerOverviewToolRow(
                                title: reservation.item.title,
                                systemImage: reservation.item.category.symbolName,
                                subtitle: AppDateFormatting.dateString(from: reservation.day.date, template: "EEE MMM d")
                            ) { EmptyView() }
                        }
                        .buttonStyle(.plain)
                        if reservation.id != pending.last?.id { TripPlannerOverviewDivider() }
                    }
                }
            }
        }
    }

    private var preparationTasksSection: some View {
        TripPlannerSectionCard(title: String(localized: "trip_planner.workspace.todos"), subtitle: "") {
            VStack(spacing: 10) {
                ForEach(overallItems.indices.filter { overallItems[$0].category != .visa && overallItems[$0].category != .packing }, id: \.self) { index in
                    TripPlannerChecklistItemEditorRow(
                        item: $overallItems[index],
                        planDate: trip.startDate ?? Date(),
                        currencyCode: plannerCurrencyCode,
                        localCurrencyCodes: tripLocalCurrencyCodes,
                        saveFeedbackNonce: saveFeedbackNonce,
                        actorId: actorId,
                        actorName: actorName,
                        showsRemove: true,
                        onRemove: { overallItems.remove(at: index) }
                    )
                }
                Menu {
                    Button {
                        overallItems.append(TripPlannerChecklistItem(category: .custom, title: String(localized: "trip_planner.checklist.custom_task")))
                    } label: {
                        Label("trip_planner.checklist.category.custom", systemImage: "checklist")
                    }
                    Button {
                        overallItems.append(TripPlannerChecklistItem(category: .insurance, title: String(localized: "trip_planner.checklist.category.insurance")))
                    } label: {
                        Label("trip_planner.checklist.category.insurance", systemImage: "cross.case")
                    }
                } label: {
                    Label("trip_planner.checklist.add_custom_item", systemImage: "plus")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Color.white.opacity(0.78), in: RoundedRectangle(cornerRadius: 16))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var itinerarySection: some View {
        TripPlannerSectionCard(
            title: "",
            subtitle: ""
        ) {
            VStack(alignment: .leading, spacing: 14) {
                if !dayPlans.isEmpty {
                    itineraryDateStrip
                }
                if showingMonthCalendar, !monthsToDisplay.isEmpty {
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

                        VStack(spacing: 8) {
                            let accommodationIndex = plan.checklistItems.firstIndex { $0.category == .accommodation }
                            if accommodationIndex == nil, !accommodationExpenses.isEmpty {
                                itineraryAccommodationSection(plan: plan, dayIndex: selectedDayIndex, itemIndex: nil)
                            }
                            ForEach(Array(plan.checklistItems.enumerated()), id: \.element.id) { itemIndex, item in
                                if itemIndex == accommodationIndex {
                                    itineraryAccommodationSection(plan: plan, dayIndex: selectedDayIndex, itemIndex: itemIndex)
                                } else {
                                    VStack(spacing: 5) {
                                        itineraryItemSummary(item)
                                        if expandedDayItemID == item.id {
                                            itineraryItemEditor(plan: plan, dayIndex: selectedDayIndex, itemIndex: itemIndex)
                                        }
                                    }
                                }
                            }
                        }

                        itineraryAddMenu(
                            items: availableDaySuggestions(for: plan),
                            addAction: { addDaySuggestion($0, to: selectedDayIndex) }
                        )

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
                                        onEdit: expense.category == .accommodation ? {
                                            accommodationNightPicker = TripPlannerAccommodationPickerRequest(expenseID: expense.id, nightKey: nil)
                                        } : nil
                                    )
                                }
                            }
                        }

                        if bookings(for: plan.date).isEmpty, let accommodationSuggestion = accommodationCarryForwardSuggestion(for: selectedDayIndex) {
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

                    }
                } else {
                    VStack(spacing: 10) {
                        TripPlannerInfoCard(
                            text: String(localized: "trip_planner.checklist.add_dates_for_daily"),
                            systemImage: "calendar.badge.plus"
                        )
                        NavigationLink {
                            TripPlannerDatesDetailPage(
                                tripStore: tripStore, initialTrip: trip, isGroupTrip: trip.isGroupTrip,
                                onSave: saveAction.handler
                            )
                        } label: {
                            TripPlannerOverviewToolRow(title: String(localized: "trip_planner.stats.add_dates"), systemImage: "calendar", subtitle: "") { EmptyView() }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func itineraryItemEditor(plan: TripPlannerDayPlan, dayIndex: Int, itemIndex: Int) -> some View {
        let item = plan.checklistItems[itemIndex]
        return TripPlannerChecklistItemEditorRow(
            item: bindingForDayItem(dayIndex: dayIndex, itemIndex: itemIndex),
            planDate: plan.date,
            currencyCode: plannerCurrencyCode,
            localCurrencyCodes: localCurrencyCodes(for: plan, at: dayIndex),
            saveFeedbackNonce: saveFeedbackNonce,
            actorId: actorId,
            actorName: actorName,
            showsRemove: true,
            moveOptions: moveOptions(for: dayIndex, item: item),
            onMove: { destinationDayPlanID in
                expandedDayItemID = nil
                moveDayItem(at: itemIndex, from: dayIndex, to: destinationDayPlanID)
            },
            onRemove: {
                expandedDayItemID = nil
                removeDayItem(at: itemIndex, from: dayIndex)
            }
        )
    }

    private func accommodationSectionID(for plan: TripPlannerDayPlan) -> UUID {
        plan.checklistItems.first { $0.category == .accommodation }?.id ?? plan.id
    }

    private func itineraryAccommodationSection(plan: TripPlannerDayPlan, dayIndex: Int, itemIndex: Int?) -> some View {
        let assigned = bookings(for: plan.date)
        let item = itemIndex.map { plan.checklistItems[$0] } ?? TripPlannerChecklistItem(
            id: plan.id, category: .accommodation, title: TripPlannerChecklistTemplates.accommodationTitle)
        let expanded = expandedDayItemID == item.id
        let titles = assigned.isEmpty ? nil : assigned.map(\.title).joined(separator: " • ")

        // These read-only booking details are projected from the ledger, NOT
        // copied into linkedExpenseAmount (which creates/synchronizes expenses).
        // Only suppress an untouched placeholder; preserve real manual entries.
        let hidesPlaceholder = !assigned.isEmpty && TripPlannerAccommodationNights.isEmptyPlaceholder(
            item, defaultTitles: TripPlannerChecklistTemplates.accommodationPlaceholderTitles)
        return VStack(spacing: 5) {
            itineraryItemSummary(item, bookingTitles: titles)
            if expanded {
                if !assigned.isEmpty {
                    accommodationBookingRows(assigned, for: plan.date)
                }
                if assigned.isEmpty {
                    accommodationLinkActions(for: plan.date)
                }
                if let itemIndex, !hidesPlaceholder {
                    itineraryItemEditor(plan: plan, dayIndex: dayIndex, itemIndex: itemIndex)
                }
            }
        }
    }

    private func itineraryItemSummary(_ item: TripPlannerChecklistItem, bookingTitles: String? = nil) -> some View {
        let expanded = expandedDayItemID == item.id
        return Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                expandedDayItemID = expanded ? nil : item.id
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: item.category.symbolName)
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 26)
                    .foregroundStyle(Theme.ink.opacity(0.75))
                VStack(alignment: .leading, spacing: 3) {
                    Text(bookingTitles != nil || item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? item.category.title : item.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                    if let bookingTitles, !expanded {
                        Text(bookingTitles)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Theme.ink.opacity(0.80))
                            .lineLimit(2)
                    } else if bookingTitles == nil, !item.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(item.notes)
                            .font(.caption)
                            .foregroundStyle(Theme.ink.opacity(0.70))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if item.isCompleted {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.ink.opacity(0.60))
            }
            .padding(12)
            .frame(minHeight: 48)
            .background(Color.white.opacity(0.85), in: RoundedRectangle(cornerRadius: 16))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("tripPlanner.itinerary.item.\(item.id.uuidString)")
        .accessibilityAddTraits(expanded ? .isSelected : [])
    }

    private var itineraryDateStrip: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                if let displayedMonthPage {
                    Text(TripPlannerAvailabilityCalculator.monthTitle(for: displayedMonthPage))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                }
                Spacer()
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { showingMonthCalendar.toggle() }
                } label: {
                    Image(systemName: showingMonthCalendar ? "calendar.circle.fill" : "calendar")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("trip_planner.workspace.calendar"))
                .accessibilityIdentifier("tripPlanner.itinerary.monthCalendar")
            }
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 7) {
                        ForEach(dayPlans) { day in
                            let selected = day.id == selectedDayPlanID
                            Button {
                                selectedDayPlanID = day.id
                                selectedMonthPage = TripPlannerAvailabilityCalculator.startOfMonth(for: day.date)
                            } label: {
                                VStack(spacing: 4) {
                                    Text(AppDateFormatting.dateString(from: day.date, template: "EEE"))
                                        .font(.caption2.weight(.medium))
                                    Text(AppDateFormatting.dateString(from: day.date, template: "d"))
                                        .font(.headline.monospacedDigit())
                                }
                                .foregroundStyle(Theme.ink)
                                .frame(minWidth: 45, minHeight: 56)
                                .background(selected ? Color(red: 0.94, green: 0.87, blue: 0.70) : Color.white.opacity(0.72), in: RoundedRectangle(cornerRadius: 13))
                                .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(selected ? Theme.ink.opacity(0.32) : .clear))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text(AppDateFormatting.dateString(from: day.date, dateStyle: .full)))
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .id(day.id)
                        }
                    }
                }
                .onAppear {
                    if let selectedDayPlanID { proxy.scrollTo(selectedDayPlanID, anchor: .center) }
                }
                .onChange(of: selectedDayPlanID) { _, id in
                    if let id {
                        withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
                    }
                }
            }
        }
    }

    private func itineraryAddMenu(items: [TripPlannerChecklistItem], addAction: @escaping (TripPlannerChecklistItem) -> Void) -> some View {
        Menu {
            ForEach(items) { item in
                Button { addAction(item) } label: { Label(item.title, systemImage: item.category.symbolName) }
            }
            Button {
                addAction(TripPlannerChecklistItem(category: .custom, title: String(localized: "trip_planner.checklist.custom_task")))
            } label: { Label("trip_planner.checklist.category.custom", systemImage: "plus") }
        } label: {
            Label("trip_planner.workspace.add_to_itinerary", systemImage: "plus")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.ink)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(Color.white.opacity(0.82), in: RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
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

    private var accommodationExpenses: [TripPlannerExpense] {
        let latest = tripStore.trips.first(where: { $0.id == trip.id })?.expenses ?? trip.expenses
        return latest.filter { $0.category == .accommodation }.sorted { $0.date < $1.date }.map { expense in
            guard let edit = accommodationNightEdits[expense.id] else { return expense }
            return expense.withAccommodationNights(edit)
        }
    }

    private func bookings(for date: Date) -> [TripPlannerExpense] {
        let key = TripPlannerAccommodationNights.key(for: date)
        return accommodationExpenses.filter { $0.accommodationNightKeys?.contains(key) == true }
    }

    private func stageAccommodationNights(expenseID: UUID, keys: Set<String>) {
        let latest = tripStore.trips.first(where: { $0.id == trip.id })?.expenses ?? trip.expenses
        guard let saved = latest.first(where: { $0.id == expenseID && $0.category == .accommodation }) else {
            accommodationNightEdits.removeValue(forKey: expenseID)
            return
        }
        if keys == Set(saved.accommodationNightKeys ?? []) {
            accommodationNightEdits.removeValue(forKey: expenseID)
        } else {
            accommodationNightEdits[expenseID] = keys
        }
        if let lastAccommodationUnlink, lastAccommodationUnlink.expenseID == expenseID,
           keys.contains(lastAccommodationUnlink.nightKey) {
            self.lastAccommodationUnlink = nil
        }
    }

    private func unlinkAccommodation(_ booking: TripPlannerExpense, from date: Date) {
        let nightKey = TripPlannerAccommodationNights.key(for: date)
        guard let current = accommodationExpenses.first(where: { $0.id == booking.id }) else { return }
        let keys = TripPlannerAccommodationNights.setting(nightKey, linked: false, in: Set(current.accommodationNightKeys ?? []))
        withAnimation(.easeInOut(duration: 0.2)) {
            stageAccommodationNights(expenseID: current.id, keys: keys)
            lastAccommodationUnlink = TripPlannerAccommodationUnlink(expenseID: current.id, nightKey: nightKey)
        }
    }

    private func undoAccommodationUnlink(_ unlink: TripPlannerAccommodationUnlink) {
        guard let booking = accommodationExpenses.first(where: { $0.id == unlink.expenseID }) else { return }
        let keys = TripPlannerAccommodationNights.setting(unlink.nightKey, linked: true, in: Set(booking.accommodationNightKeys ?? []))
        withAnimation(.easeInOut(duration: 0.2)) {
            stageAccommodationNights(expenseID: booking.id, keys: keys)
            lastAccommodationUnlink = nil
            if let index = selectedDayIndex {
                expandedDayItemID = accommodationSectionID(for: dayPlans[index])
            }
        }
    }

    private func accommodationBookingRows(_ assigned: [TripPlannerExpense], for date: Date) -> some View {
        VStack(spacing: 6) {
            ForEach(assigned) { booking in
                let receipt = booking.receiptDisplay(snapshot: currencyPreferenceStore.exchangeRateSnapshot)
                VStack(alignment: .leading, spacing: 0) {
                    Button {
                        accommodationNightPicker = TripPlannerAccommodationPickerRequest(expenseID: booking.id, nightKey: nil)
                    } label: {
                        HStack(alignment: .center, spacing: 10) {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(booking.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Theme.ink)
                                if let amount = receipt.amount {
                                    Text(String(localized: "Booking total", table: "TripAccommodationLinks") + ": " + (receipt.kind == .estimated ? "≈ " : "") + AppCurrencyFormatter.string(amount: amount, currencyCode: receipt.currencyCode, minimumFractionDigits: 2))
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(Theme.ink.opacity(0.72))
                                }
                            }
                            Spacer(minLength: 6)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Theme.ink.opacity(0.5))
                        }
                        .padding(12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("tripPlanner.itinerary.booking.\(booking.id.uuidString)")
                    Divider().padding(.horizontal, 12)
                    Button {
                        unlinkAccommodation(booking, from: date)
                    } label: {
                        Label(String(localized: "Unlink booking", table: "TripAccommodationLinks"), systemImage: "link")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .padding(.horizontal, 12)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("tripPlanner.itinerary.unlinkBooking.\(booking.id.uuidString)")
                }
                .background(Theme.controlPaper.opacity(0.96), in: RoundedRectangle(cornerRadius: 14))
            }
        }
    }

    @ViewBuilder
    private func accommodationLinkActions(for date: Date) -> some View {
        let nightKey = TripPlannerAccommodationNights.key(for: date)
        let undo = lastAccommodationUnlink.flatMap { unlink in
            unlink.nightKey == nightKey && accommodationExpenses.contains(where: { $0.id == unlink.expenseID }) ? unlink : nil
        }
        if !accommodationExpenses.isEmpty {
            HStack(spacing: 8) {
                Button {
                    accommodationNightPicker = TripPlannerAccommodationPickerRequest(expenseID: nil, nightKey: nightKey)
                } label: {
                    Label(String(localized: "Link booking", table: "TripAccommodationLinks"), systemImage: "link")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("tripPlanner.itinerary.linkBooking")
                if let undo {
                    Button { undoAccommodationUnlink(undo) } label: {
                        Text(String(localized: "Undo unlink", table: "TripAccommodationLinks"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.ink)
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("tripPlanner.itinerary.undoUnlink")
                }
            }
            .padding(.horizontal, 12)
            .background(Theme.controlPaper.opacity(0.90), in: RoundedRectangle(cornerRadius: 14))
        }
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
        let newItem = item.duplicatedForNewChecklistEntry()
        updatedItems.append(newItem)
        expandedDayItemID = newItem.id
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

    private func adoptLatestChecklist(from trips: [TripPlannerTrip]? = nil) {
        guard !hasUnsavedChanges, !isShowingPackingList,
              let latest = (trips ?? tripStore.trips).first(where: { $0.id == trip.id }),
              latest != trip else { return }
        trip = latest
        overallItems = TripPlannerChecklistBuilder.syncedOverallChecklistItems(
            existingItems: latest.overallChecklistItems, countries: countries, groupVisaNeeds: groupVisaNeeds
        )
        dayPlans = Self.sanitizedChecklistItemIDs(in: TripPlannerDayPlanBuilder.syncedDayPlans(
            existingPlans: latest.dayPlans, startDate: latest.startDate, endDate: latest.endDate,
            countries: zip(latest.countryIds, latest.countryNames).map { ($0, $1) }
        ))
        packingProgressEntries = latest.packingProgressEntries
        lastSavedSnapshot = currentDraftSnapshot
    }

    private func persistChecklist() {
        let snapshot = currentDraftSnapshot
        let trip = tripStore.trips.first(where: { $0.id == self.trip.id }) ?? self.trip

        let hasDayPlanEdits = mode == .itinerary && snapshot.dayPlans != lastSavedSnapshot.dayPlans
        let updatedExpenses = mode == .itinerary
            ? TripPlannerAccommodationNights.applying(accommodationNightEdits, to: trip.expenses)
            : trip.expenses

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
                dayPlans: hasDayPlanEdits ? snapshot.dayPlans : trip.dayPlans,
                overallChecklistItems: mode == .preparation ? snapshot.overallItems : trip.overallChecklistItems,
                packingProgressEntries: mode == .preparation ? snapshot.packingProgressEntries : trip.packingProgressEntries,
                expenses: updatedExpenses
            )
        )

        accommodationNightEdits = [:]
        lastAccommodationUnlink = nil
        lastSavedSnapshot = snapshot
        adoptLatestChecklist()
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

private struct TripPlannerAccommodationUnlink {
    let expenseID: UUID
    let nightKey: String
}

private struct TripPlannerAccommodationPickerRequest: Identifiable {
    let id = UUID()
    let expenseID: UUID?
    let nightKey: String?
}

private struct TripPlannerAccommodationNightPicker: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var currencyPreferenceStore: CurrencyPreferenceStore

    let request: TripPlannerAccommodationPickerRequest
    let expenses: [TripPlannerExpense]
    let onApply: (UUID, Set<String>) -> Void
    @State private var selectedKeys: Set<String> = []

    private var selectedExpense: TripPlannerExpense? {
        expenses.first { $0.id == request.expenseID }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let selectedExpense {
                        bookingHeader(selectedExpense)
                            .padding(14)
                            .background(Theme.controlPaper, in: RoundedRectangle(cornerRadius: 16))
                        TripPlannerStayDateFields(keys: $selectedKeys, defaultDate: selectedExpense.date)
                    } else {
                        ForEach(expenses) { booking in
                            Button {
                                guard let night = request.nightKey else { return }
                                onApply(booking.id, Set(booking.accommodationNightKeys ?? []).union([night]))
                                dismiss()
                            } label: {
                                HStack(spacing: 12) {
                                    bookingHeader(booking)
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Theme.ink.opacity(0.5))
                                }
                                .padding(14)
                                .background(Theme.controlPaper, in: RoundedRectangle(cornerRadius: 16))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("tripPlanner.itinerary.chooseBooking.\(booking.id.uuidString)")
                        }
                    }
                }
                .padding(18)
            }
            .background(Theme.paper.ignoresSafeArea())
            .navigationTitle(selectedExpense == nil
                ? String(localized: "Choose booking", table: "TripAccommodationLinks")
                : String(localized: "Stay dates", table: "TripAccommodationLinks"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "common.cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if let selectedExpense {
                        Button(String(localized: "trip_planner.checklist.apply")) {
                            onApply(selectedExpense.id, selectedKeys)
                            dismiss()
                        }
                        .fontWeight(.semibold)
                        .accessibilityIdentifier("tripPlanner.itinerary.applyNights")
                    }
                }
            }
            .toolbarBackground(Theme.paper, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .tint(Theme.ink)
        }
        .presentationDetents(selectedExpense == nil ? [.large] : [.medium, .large])
        .presentationDragIndicator(.visible)
        .onAppear { selectedKeys = Set(selectedExpense?.accommodationNightKeys ?? []) }
    }

    private func bookingHeader(_ expense: TripPlannerExpense) -> some View {
        let receipt = expense.receiptDisplay(snapshot: currencyPreferenceStore.exchangeRateSnapshot)
        return VStack(alignment: .leading, spacing: 5) {
            Text(expense.title)
                .font(.headline)
                .foregroundStyle(Theme.ink)
                .multilineTextAlignment(.leading)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let amount = receipt.amount {
                    Text((receipt.kind == .estimated ? "≈ " : "") + AppCurrencyFormatter.string(amount: amount, currencyCode: receipt.currencyCode, minimumFractionDigits: 2))
                        .font(.subheadline.weight(.semibold))
                }
                Text(AppDateFormatting.dateString(from: expense.date, dateStyle: .medium))
                    .font(.caption)
            }
            .foregroundStyle(Theme.ink.opacity(0.72))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Shared date control for both the expense editor and the itinerary booking.
/// The stored keys are exact nights; viewing an old non-contiguous booking does not silently fill gaps.
private struct TripPlannerStayDateFields: View {
    @Binding var keys: Set<String>
    let defaultDate: Date

    private var dates: [Date] { keys.sorted().compactMap { TripPlannerAccommodationNights.date(for: $0) } }
    private var checkIn: Date { dates.first ?? Calendar.current.startOfDay(for: defaultDate) }
    private var checkOut: Date { TripPlannerAccommodationNights.nextDay(dates.last ?? checkIn) }
    private var isContinuous: Bool { keys == TripPlannerAccommodationNights.range(from: checkIn, to: checkOut) }
    private var latestCheckout: Date { Calendar.current.date(byAdding: .day, value: 3660, to: checkIn) ?? checkOut }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(String(localized: "Stay dates", table: "TripAccommodationLinks"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.ink.opacity(0.72))
                Spacer()
                if !dates.isEmpty {
                    Button(String(localized: "common.clear")) { keys = [] }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("tripPlanner.expenses.clearStayDates")
                }
            }
            VStack(spacing: 0) {
                if dates.isEmpty {
                    Button {
                        keys = TripPlannerAccommodationNights.range(from: checkIn, to: TripPlannerAccommodationNights.nextDay(checkIn))
                    } label: {
                        Label(String(localized: "Add stay dates", table: "TripAccommodationLinks"), systemImage: "calendar.badge.plus")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 14)
                    .accessibilityIdentifier("tripPlanner.expenses.addStayDates")
                } else {
                    DatePicker(String(localized: "Check-in", table: "TripAccommodationLinks"), selection: Binding(
                        get: { checkIn }, set: { start in
                            let end = checkOut > start && checkOut <= (Calendar.current.date(byAdding: .day, value: 3660, to: start) ?? start)
                                ? checkOut : TripPlannerAccommodationNights.nextDay(start)
                            keys = TripPlannerAccommodationNights.range(from: start, to: end)
                        }), displayedComponents: .date)
                        .accessibilityIdentifier("tripPlanner.expenses.checkIn")
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                    Divider().padding(.leading, 14)
                    DatePicker(String(localized: "Check-out", table: "TripAccommodationLinks"), selection: Binding(
                        get: { checkOut }, set: { end in keys = TripPlannerAccommodationNights.range(from: checkIn, to: end) }),
                        in: TripPlannerAccommodationNights.nextDay(checkIn)...max(latestCheckout, checkOut), displayedComponents: .date)
                        .accessibilityIdentifier("tripPlanner.expenses.checkOut")
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                    if !isContinuous {
                        Text(String(localized: "Stay nights", table: "TripAccommodationLinks") + ": " + dates.map { AppDateFormatting.dateString(from: $0, dateStyle: .short) }.joined(separator: ", "))
                            .font(.caption)
                            .foregroundStyle(Theme.ink.opacity(0.72))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                    }
                }
            }
            .font(.subheadline.weight(.medium))
            .datePickerStyle(.compact)
            .tint(Theme.ink)
            .foregroundStyle(Theme.ink)
            .background(Color.white.opacity(0.84), in: RoundedRectangle(cornerRadius: 16))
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
                .floatingDockViewport()
                .scrollIndicators(.hidden)
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .tripPlannerNavigationChrome { EmptyView() }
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
                            subtitle: ""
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
                        
                        if !sharedEntries.isEmpty {
                            TripPlannerSectionCard(
                                title: String(localized: "trip_planner.packing.progress_title"),
                                subtitle: String(format: String(localized: "trip_planner.packing.progress_subtitle_format"), locale: AppDisplayLocale.current, actorDisplayName)
                            ) {
                                VStack(spacing: 10) {
                                    ForEach(sharedEntries) { entry in
                                        TripPlannerPersonalPackingEntryRow(
                                            entry: entry,
                                            isChecked: checkedEntryIDs.contains(entry.id),
                                            onToggle: { togglePersonalEntry(entry.id) }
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
                .floatingDockViewport()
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
                        // Visa titles contain both a traveler's name and a
                        // country. Allow long and mixed-script titles to wrap
                        // without losing their text or changing the stored value.
                        TextField(titlePlaceholder, text: titleBinding, axis: item.category == .visa ? .vertical : .horizontal)
                            .textInputAutocapitalization(.sentences)
                            .font(.system(size: 15, weight: .bold))
                            .multilineTextAlignment(.leading)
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
    var compact = false

    private var totalSpent: Double {
        expenses.reduce(0) { $0 + $1.totalAmount }
    }

    private var settlementStatus: String {
        if expenses.isEmpty {
            return String(localized: "trip_planner.expenses.stats.empty")
        }
        return expenses.allSatisfy(\.isSettled)
            ? String(localized: "trip_planner.expenses.settled_up")
            : String(localized: "trip_planner.expenses.stats.unpaid_balances")
    }

    @ViewBuilder
    var body: some View {
        if compact {
            TripPlannerOverviewToolRow(
                title: String(localized: "trip_planner.expenses.title"),
                systemImage: "creditcard",
                subtitle: String(localized: "trip_planner.expenses.stats.total_logged")
            ) {
                VStack(alignment: .trailing, spacing: 3) {
                    amountValue(totalSpent, size: 17)
                    Text(settlementStatus)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(Theme.ink.opacity(0.72))
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 130, alignment: .trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else {
            TripPlannerStatPill(
                title: String(localized: "trip_planner.expenses.stats.total_logged"),
                detail: settlementStatus
            ) {
                amountValue(totalSpent)
            }
        }
    }

    @ViewBuilder
    private func amountValue(_ amount: Double, size: CGFloat = 29) -> some View {
        AppCurrencyAmountLabel(
            usdAmount: amount,
            requestedCurrencyCode: currencyCode,
            snapshot: currencyPreferenceStore.tripExchangeRateSnapshot,
            font: .system(size: size, weight: .bold),
            fontSize: size,
            color: .black,
            minimumFractionDigits: 2
        )
    }
}

private struct TripPlannerExpensesSection: View {
    let expenses: [TripPlannerExpense]
    let participants: [TripPlannerFriendSnapshot]
    let currencyCode: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TripPlannerExpensesPreviewSection(expenses: expenses, currencyCode: currencyCode)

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

}

private struct TripPlannerExpensesEditorView: View {
    @ObservedObject var tripStore: TripPlannerStore
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var currencyPreferenceStore: CurrencyPreferenceStore

    @State private var trip: TripPlannerTrip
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
    @State private var expenseExportFile: TripPlannerExpenseExportFile?
    @State private var expenseExportDirectory: URL?
    @State private var showsExpenseExportError = false

    init(
        tripStore: TripPlannerStore,
        trip: TripPlannerTrip,
        participants: [TripPlannerFriendSnapshot],
        currencyCode: String,
        onSave: @escaping (TripPlannerTrip) -> Void
    ) {
        self.tripStore = tripStore
        _trip = State(initialValue: trip)
        self.participants = participants
        self.initialCurrencyCode = currencyCode
        self.onSave = onSave
        let currencyContext = TripPlannerCountryCurrencyContext.make(countryIds: trip.countryIds)
        self.countryCurrencyCodesByID = currencyContext.codesByCountryID
        self.tripLocalCurrencyCodes = currencyContext.localCurrencyCodes
        _expenses = State(initialValue: Self.sortedExpenses(trip.expenses))
    }

    private var expenseParticipants: [TripPlannerExpenseParticipant] {
        let live = trip.plannerExpenseParticipants(preferredCurrentUser: participants.first {
            $0.id == SupabaseManager.shared.currentUserId
        })
        let resolved = Dictionary(participants.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return (live.isEmpty ? participants : live.map { resolved[$0.id] ?? $0 })
            .map(TripPlannerExpenseParticipant.init(friend:))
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

    private var reportingCurrencySuggestions: [String] {
        var codes = tripLocalCurrencyCodes
        for expense in expenses {
            if let entryCode = expense.entryCurrencyCode { codes.append(entryCode) }
            if let chargedCode = expense.chargedCurrencyCode { codes.append(chargedCode) }
        }
        return codes
    }

    @ViewBuilder
    private var spendingBreakdownSection: some View {
        if !expenses.isEmpty {
            TripPlannerEditableSectionCard(
                title: String(localized: "trip_planner.expenses.spending_breakdown"),
                subtitle: ""
            ) {
                expenseExportMenu
            } content: {
                TripPlannerExpenseCategoryBreakdownView(
                    breakdown: categoryBreakdown,
                    totalSpent: expenses.reduce(0) { $0 + $1.totalAmount },
                    currencyCode: currencyCode
                )
            }
        }
    }

    private var expenseExportMenu: some View {
        Menu {
            Button {
                exportExpenses(as: .pdf)
            } label: {
                Label(String(localized: "PDF report", table: "TripExpenseExport"), systemImage: "doc.richtext")
            }
            Button {
                exportExpenses(as: .csv)
            } label: {
                Label(String(localized: "CSV spreadsheet", table: "TripExpenseExport"), systemImage: "tablecells")
            }
        } label: {
            Label(String(localized: "Export", table: "TripExpenseExport"), systemImage: "square.and.arrow.up")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.black)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(.white.opacity(0.85), in: Capsule())
                .fixedSize(horizontal: true, vertical: false)
        }
        .accessibilityLabel(String(localized: "Export expenses", table: "TripExpenseExport"))
        .accessibilityHint(String(localized: "Share the full trip expense report as PDF or CSV", table: "TripExpenseExport"))
    }

    private func exportExpenses(as format: TripPlannerExpenseExportFormat) {
        // Snapshot the editor's current state, including settlement edits.
        // Generating a report must never call persistExpenses or change the trip.
        let names = Dictionary(expenseParticipants.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let report = TripPlannerExpenseExportReport(
            tripTitle: trip.title,
            expenses: expenses,
            participantNames: names,
            reportingCurrency: currencyCode,
            snapshot: currencyPreferenceStore.tripExchangeRateSnapshot,
            categoryName: { $0.categoryDisplayTitle },
            payerShare: { $0.payerShare }
        )
        do {
            let file = try TripPlannerExpenseExportFile.make(report: report, format: format)
            expenseExportDirectory = file.directory
            expenseExportFile = file
        } catch {
            showsExpenseExportError = true
        }
    }

    private var outstandingBalancesSection: some View {
        TripPlannerEditableSectionCard(
            title: String(localized: "trip_planner.expenses.outstanding_balances"),
            subtitle: ""
        ) {
            TripPlannerReportingCurrencyControl(
                tripID: trip.id,
                fallback: initialCurrencyCode,
                suggestedCodes: reportingCurrencySuggestions
            )
        } content: {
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
    }

    var body: some View {
        ZStack {
            Theme.pageBackground("travel2")
                .ignoresSafeArea()

            VStack(spacing: 0) {
                Theme.titleBanner(String(localized: "trip_planner.expenses.title"))

                ScrollView {
                    VStack(spacing: 18) {
                        spendingBreakdownSection
                        outstandingBalancesSection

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
                                LazyVStack(spacing: 10) {
                                    ForEach(expenses) { expense in
                                        TripPlannerExpenseRow(
                                            expense: expense,
                                            participants: expenseParticipants,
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
                .floatingDockViewport()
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
        .sheet(item: $expenseExportFile, onDismiss: {
            if let directory = expenseExportDirectory {
                try? FileManager.default.removeItem(at: directory)
            }
            expenseExportDirectory = nil
        }) { file in
            TripPlannerExpenseShareSheet(file: file)
        }
        .alert(String(localized: "Couldn’t export expenses", table: "TripExpenseExport"), isPresented: $showsExpenseExportError) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(String(localized: "Please try exporting again.", table: "TripExpenseExport"))
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(composerPresentation != nil)
        .onAppear {
            logCurrencyContext("appear")
        }
        .pageRefresh(scope: trip.id.uuidString) {
            await tripStore.refresh()
            adoptLatestExpenses()
            await currencyPreferenceStore.refreshRatesIfNeeded()
        }
        .onReceive(tripStore.$trips) { adoptLatestExpenses(from: $0) }
        .onChange(of: composerPresentation != nil) { _, editing in
            if !editing { adoptLatestExpenses() }
        }
        .onChange(of: selectedBalance != nil) { _, editing in
            if !editing { adoptLatestExpenses() }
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

    private func latestExpenseTrip(from trips: [TripPlannerTrip]? = nil) -> TripPlannerTrip {
        ((trips ?? tripStore.trips).first(where: { $0.id == trip.id }) ?? trip)
            .normalizedForPersistence(currentUser: nil)
    }

    private func adoptLatestExpenses(from trips: [TripPlannerTrip]? = nil) {
        // Do not replace any live amount, settlement, or deletion draft.
        guard composerPresentation == nil, selectedBalance == nil else { return }
        let latest = latestExpenseTrip(from: trips)
        guard latest != trip else { return }
        trip = latest
        expenses = Self.sortedExpenses(latest.expenses)
    }

    private func persistExpenses() {
        let latest = latestExpenseTrip()
        let merged = TripPlannerRefreshMerge.expenses(
            baseline: trip.expenses, edited: expenses, latest: latest.expenses
        )
        let latestByID = Dictionary(latest.expenses.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let baselineByID = Dictionary(trip.expenses.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let editedByID = Dictionary(expenses.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let preservingNights = merged.map { expense in
            guard let current = latestByID[expense.id], let baseline = baselineByID[expense.id],
                  let edited = editedByID[expense.id], edited != baseline else { return expense }
            return TripPlannerAccommodationNights.preservingConcurrentEdits(baseline: baseline, edited: edited, latest: current)
        }
        let tripWithChecklistUpdates = latest.applyingExpenseEditsToLinkedChecklistItems(preservingNights)
        let normalizedTrip = tripWithChecklistUpdates.normalizedForPersistence(currentUser: nil)
        trip = normalizedTrip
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

enum TripPlannerRefreshMerge {
    /// Apply only edits made against the editor's baseline to the newest trip.
    /// Unchanged rows retain server updates, including new expenses from others.
    static func expenses<T: Identifiable & Equatable>(baseline: [T], edited: [T], latest: [T]) -> [T] {
        let old = Dictionary(baseline.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let changed = Dictionary(edited.filter { old[$0.id] != $0 }.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let editedIDs = Set(edited.map(\.id))
        let deleted = Set(old.keys).subtracting(editedIDs)
        let latestIDs = Set(latest.map(\.id))
        return latest.filter { !deleted.contains($0.id) }.map { changed[$0.id] ?? $0 }
            + edited.filter { changed[$0.id] != nil && !latestIDs.contains($0.id) }
    }
}

private struct TripPlannerReportingCurrencyControl: View {
    @EnvironmentObject private var currencyPreferenceStore: CurrencyPreferenceStore
    @State private var showsRateDetails = false
    let tripID: UUID
    let fallback: String
    var suggestedCodes: [String] = []
    private var code: String {
        currencyPreferenceStore.reportingCurrency(for: tripID, fallback: fallback)
    }
    private var selectedCode: String {
        currencyPreferenceStore.tripReportingCurrencies[tripID.uuidString] ?? fallback
    }
    private var suggested: [String] {
        var seen = Set<String>()
        return ([selectedCode] + suggestedCodes + [currencyPreferenceStore.defaultCurrencyCode, "USD"])
            .compactMap { AppCurrencyCatalog.normalizedCode($0) }
            .filter { seen.insert($0).inserted }
    }

    private func currencyOption(_ option: String) -> some View {
        Button {
            currencyPreferenceStore.setReportingCurrency(option, for: tripID)
        } label: {
            if selectedCode == option {
                Label("\(option) \(AppCurrencyCatalog.symbol(for: option)) • \(AppCurrencyCatalog.displayName(for: option))", systemImage: "checkmark")
            } else {
                Text("\(option) \(AppCurrencyCatalog.symbol(for: option)) • \(AppCurrencyCatalog.displayName(for: option))")
            }
        }
    }

    private var rateDetails: String {
        let details = currencyPreferenceStore.tripRateDescription(for: selectedCode)
        if selectedCode != code {
            return "\(selectedCode) rate unavailable. Totals are shown in USD until a rate is available.\n\n" + details
        }
        return details
    }

    private var currencyMenu: some View {
        Menu {
            Section(String(localized: "common.suggested")) {
                ForEach(suggested, id: \.self) { currencyOption($0) }
            }
            Button {
                showsRateDetails = true
            } label: {
                Label("Exchange rate details", systemImage: "info.circle")
            }
            Divider()
            ForEach(AppCurrencyCatalog.supportedCodes.filter { !suggested.contains($0) }, id: \.self) {
                currencyOption($0)
            }
        } label: {
            HStack(spacing: 5) {
                if selectedCode != code {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.orange)
                }
                Text("\(code) \(AppCurrencyCatalog.symbol(for: code))")
                    .font(.system(size: 13, weight: .bold))
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(.white.opacity(0.85), in: Capsule())
            .fixedSize(horizontal: true, vertical: false)
        }
        .foregroundStyle(.black)
        .accessibilityLabel("Trip totals currency: \(AppCurrencyCatalog.displayName(for: code)), \(code)")
        .accessibilityHint("Change reporting currency or view exchange rate details")
        .alert("Exchange rate", isPresented: $showsRateDetails) {
            Button("Done", role: .cancel) { }
        } message: {
            Text(rateDetails)
        }
    }

    var body: some View {
        currencyMenu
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
                usdAmount: abs(balance.amount),
                requestedCurrencyCode: currencyCode,
                snapshot: currencyPreferenceStore.tripExchangeRateSnapshot,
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
    @State private var expenseRate: TripPlannerLockedExpenseRate?
    @State private var entryCurrencyCode: String
    @State private var category: TripPlannerExpenseCategory = .other
    @State private var customCategoryName = ""
    @State private var selectedPayerId: String = ""
    @State private var splitMode: TripPlannerExpenseSplitMode = .everyone
    @State private var expenseDate = Date()
    @State private var stayNightKeys: Set<String> = []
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
        _stayNightKeys = State(initialValue: Set(existingExpense?.accommodationNightKeys ?? []))
        let resolvedEntryCode = existingExpense.map { $0.entryCurrencyCode ?? "USD" }
            ?? (suggestedCurrencyCodes(Date()).count == 1
                ? suggestedCurrencyCodes(Date()).first ?? currencyCode : currencyCode)
        // Historical non-USD entries have their entry code, but the exact
        // receipt amount may not exist. Keep the code and use a blank field
        // until the traveler explicitly restores a receipt.
        _entryCurrencyCode = State(initialValue: resolvedEntryCode)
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
            && (preservesSavedPrice || validEnteredAmount != nil)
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

    private var validEnteredAmount: Double? {
        guard let amount = parsedAmount else { return nil }
        let scale = pow(10.0, Double(AppCurrencyCatalog.minorUnitDigits(for: entryCurrencyCode)))
        guard (amount * scale).isFinite, abs(amount * scale - (amount * scale).rounded()) < 0.0001 else { return nil }
        return amount
    }

    private var preservesSavedPrice: Bool {
        existingExpense?.hasUnchangedEntryPrice(
            amount: parsedAmount, currencyCode: entryCurrencyCode,
            isEmpty: amountText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ) == true
    }

    private var restoresHistoricalReceipt: Bool {
        existingExpense?.restoresMissingReceipt(amount: validEnteredAmount, currencyCode: entryCurrencyCode) == true
    }

    private var actualAmount: Double? {
        if preservesSavedPrice, let existingExpense {
            return existingExpense.chargedAmount ?? existingExpense.originalAmount ?? existingExpense.totalAmount
        }
        return validEnteredAmount
    }

    private var actualCode: String {
        if preservesSavedPrice, let existingExpense {
            return existingExpense.chargedCurrencyCode
                ?? (existingExpense.originalAmount == nil ? "USD" : existingExpense.entryCurrencyCode ?? "USD")
        }
        return entryCurrencyCode
    }

    private var ledgerAmount: Double? {
        if preservesSavedPrice || restoresHistoricalReceipt { return existingExpense?.totalAmount }
        guard let actualAmount, let rate = effectiveExpenseRate, rate.currencyCode == entryCurrencyCode else { return nil }
        return TripPlannerLockedExpenseRate.convertToUSD(amount: actualAmount, rate: rate.usdPerUnit)
    }

    private func suggestedRate(for code: String) -> TripPlannerLockedExpenseRate? {
        if code == "USD" {
            return TripPlannerLockedExpenseRate(currencyCode: code, usdPerUnit: 1, source: "USD (no conversion)")
        }
        if let existingExpense, existingExpense.entryCurrencyCode == code, existingExpense.chargedAmount == nil,
           let receipt = existingExpense.originalAmount, receipt.isFinite, receipt > 0 {
            let rate = existingExpense.ledgerExchangeRate ?? existingExpense.totalAmount / receipt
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

    private func loadExpenseRate() {
        expenseRate = suggestedRate(for: entryCurrencyCode)
    }

    private var effectiveExpenseRate: TripPlannerLockedExpenseRate? {
        if restoresHistoricalReceipt, let original = validEnteredAmount,
           let total = existingExpense?.totalAmount, total.isFinite, total > 0 {
            return TripPlannerLockedExpenseRate(currencyCode: entryCurrencyCode, usdPerUnit: total / original,
                source: "Recovered from recorded USD value")
        }
        if expenseRate?.currencyCode == entryCurrencyCode { return expenseRate }
        return suggestedRate(for: entryCurrencyCode)
    }

    private var historicalDisplay: TripPlannerReceiptDisplay? {
        guard let existingExpense, existingExpense.originalAmount == nil,
              existingExpense.entryCurrencyCode != "USD",
              entryCurrencyCode == (existingExpense.entryCurrencyCode ?? "USD") else { return nil }
        return existingExpense.receiptDisplay(snapshot: currencyPreferenceStore.exchangeRateSnapshot)
    }

    private var pricePlaceholder: String {
        if let display = historicalDisplay, display.kind == .estimated, let amount = display.amount {
            return "≈" + AppCurrencyFormatter.editableText(amount: amount, currencyCode: entryCurrencyCode, locale: .current)
        }
        return "0.00"
    }

    @ViewBuilder
    private var priceStatus: some View {
        if let display = historicalDisplay, amountText.isEmpty, let existingExpense {
            VStack(alignment: .leading, spacing: 4) {
                Text(display.kind == .currencyUnknown
                     ? "Original currency unknown • saved balance in USD"
                     : display.kind == .estimated
                        ? "Estimated amount • enter the exact price if known"
                        : "Exact historical amount unavailable • saved balance kept")
                Text("Recorded: " + AppCurrencyFormatter.string(amount: existingExpense.totalAmount, currencyCode: "USD", minimumFractionDigits: 2))
            }
            .font(.caption)
            .foregroundStyle(.black.opacity(0.65))
        } else if let existingExpense,
                  preservesSavedPrice,
                  existingExpense.ledgerExchangeRateSource?.hasPrefix("Reconstructed from full-precision USD ledger") == true {
            VStack(alignment: .leading, spacing: 4) {
                Text("Original price reconstructed from the saved conversion, not independently verified against a receipt.")
                if let rate = existingExpense.ledgerExchangeRate, rate.isFinite, rate > 0 {
                    Text("Inferred rate: 1 USD = \(String(format: "%.6f", 1 / rate)) \(entryCurrencyCode)")
                }
                Text("Recorded: " + AppCurrencyFormatter.string(amount: existingExpense.totalAmount, currencyCode: "USD", minimumFractionDigits: 2))
            }
            .font(.caption)
            .foregroundStyle(.black.opacity(0.65))
        } else if validEnteredAmount != nil && ledgerAmount == nil {
            Text("Exchange rate unavailable for \(entryCurrencyCode). Try again when rates refresh.")
                .font(.caption)
                .foregroundStyle(.red)
        } else if let existingExpense, existingExpense.chargedAmount != nil, !preservesSavedPrice {
            Text("Changing the price replaces the previously recorded charge.")
                .font(.caption)
                .foregroundStyle(.black.opacity(0.65))
        }
    }

    private var expenseDateInput: some View {
        DatePicker("Date", selection: $expenseDate, displayedComponents: .date)
            .labelsHidden()
            .datePickerStyle(.compact)
            .tint(.black)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 6)
            .padding(.vertical, 8)
            .background(.white.opacity(0.84), in: RoundedRectangle(cornerRadius: 14))
    }

    private var expensePriceInput: some View {
        TripPlannerCurrencyInput(
            title: "",
            currencyCode: entryCurrencyCode,
            currencySelection: $entryCurrencyCode,
            suggestedCurrencyCodes: [currencyPreferenceStore.defaultCurrencyCode]
                + suggestedCurrencyCodes(expenseDate).map(Optional.some),
            text: $amountText,
            placeholder: pricePlaceholder,
            compact: true
        )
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
                        TextField("Expense name", text: $title)
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(.black)
                            .padding(14)
                            .background(.white, in: RoundedRectangle(cornerRadius: 14))
                            .accessibilityIdentifier("expenseTitle")

                        HStack(alignment: .center, spacing: 8) {
                            expenseDateInput
                            expensePriceInput
                        }
                        priceStatus

                        VStack(alignment: .leading, spacing: 12) {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("trip_planner.expenses.category")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(.black.opacity(0.72))

                                Menu {
                                    ForEach(TripPlannerExpenseCategory.allCases) { category in
                                        Button {
                                            self.category = category
                                            self.customCategoryName = ""
                                        } label: {
                                            if self.category == category && customCategoryName.isEmpty {
                                                Label(category.title, systemImage: "checkmark")
                                            } else {
                                                Text(category.title)
                                            }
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

                        if category == .accommodation {
                            TripPlannerStayDateFields(keys: $stayNightKeys, defaultDate: expenseDate)
                        }

                        HStack(alignment: .center, spacing: 12) {
                            Text("trip_planner.expenses.paid_by")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.black.opacity(0.72))

                            Menu {
                                ForEach(participants) { participant in
                                    Button {
                                        selectedPayerId = participant.id
                                    } label: {
                                        if selectedPayerId == participant.id {
                                            Label(participant.name, systemImage: "checkmark")
                                        } else {
                                            Text(participant.name)
                                        }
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
            normalizeShareStates()
        }
        .onChange(of: entryCurrencyCode) { _, _ in
            loadExpenseRate()
            normalizeShareStates()
        }
        .onChange(of: currencyPreferenceStore.exchangeRateSnapshot) { _, _ in
            // Only fill a missing rate after a background fetch; never replace a locked one.
            if expenseRate == nil { loadExpenseRate() }
        }
    }

    private func saveExpense() {
        guard
            preservesSavedPrice || validEnteredAmount != nil,
            let payer = participants.first(where: { $0.id == selectedPayerId })
        else {
            return
        }

        let beneficiaries = selectedBeneficiaries
        guard let amountInUSD = ledgerAmount, let actualAmount, actualAmount > 0 else { return }
        let keepSavedPrice = preservesSavedPrice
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

        // If only stay dates changed, return the exact original ledger entry with new metadata.
        if let existingExpense, category == .accommodation, existingExpense.category == category,
           keepSavedPrice, unchangedAllocation, existingExpense.splitMode == splitMode,
           existingExpense.title == title.trimmingCharacters(in: .whitespacesAndNewlines),
           existingExpense.date == expenseDate,
           existingExpense.otherParticipantShares.allSatisfy({ share in
               shareStates[share.participantId]?.isPaid == share.isPaid &&
               shareStates[share.participantId]?.paymentMethod == share.paymentMethod
           }) {
            onSaveExpense(existingExpense.withAccommodationNights(stayNightKeys))
            return
        }

        onSaveExpense(
            TripPlannerExpense(
                id: existingExpense?.id ?? UUID(),
                linkedChecklistItemId: existingExpense?.linkedChecklistItemId,
                category: category,
                customCategoryName: customCategoryName,
                entryCurrencyCode: keepSavedPrice ? existingExpense?.entryCurrencyCode : entryCurrencyCode,
                originalAmount: keepSavedPrice ? existingExpense?.originalAmount : validEnteredAmount,
                chargedAmount: keepSavedPrice ? existingExpense?.chargedAmount : nil,
                chargedCurrencyCode: keepSavedPrice ? existingExpense?.chargedCurrencyCode : nil,
                ledgerExchangeRate: keepSavedPrice ? existingExpense?.ledgerExchangeRate : effectiveExpenseRate?.usdPerUnit,
                ledgerExchangeRateSource: keepSavedPrice ? existingExpense?.ledgerExchangeRateSource : effectiveExpenseRate?.source,
                title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                totalAmount: amountInUSD,
                paidById: payer.id,
                paidByName: payer.name,
                paidByUsername: payer.username,
                splitMode: splitMode,
                date: expenseDate,
                participantIds: beneficiaries.map(\.id),
                participantNames: beneficiaries.map(\.name),
                shares: convertedShares,
                accommodationNightKeys: category == .accommodation ? Array(stayNightKeys) : nil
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
            VStack(alignment: .leading, spacing: 6) {
                expenseHeading(showsChevron: showsChevron)
                categoryAndDateRow
                TripPlannerDetectedLinkList(text: expense.title)
            }

            payerAndSharersRow

            if let charged = expense.chargedAmount, let code = expense.chargedCurrencyCode {
                Text(String(localized: "Actual charge", table: "TripExpenseExport") + ": " + AppCurrencyFormatter.string(amount: charged, currencyCode: code, minimumFractionDigits: 2))
                    .font(.caption.bold())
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

    private func expenseHeading(showsChevron: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(expense.title)
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(.black)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            priceLabel
                .layoutPriority(1)

            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.black.opacity(0.38))
                    .accessibilityHidden(true)
            }
        }
    }

    private var priceLabel: some View {
        HStack(spacing: 3) {
            if receipt.kind == .estimated {
                Text("≈").font(.caption.bold())
                    .accessibilityLabel(String(localized: "Estimated", table: "TripExpenseExport"))
            } else if receipt.kind == .currencyUnknown {
                Image(systemName: "questionmark.circle")
                    .font(.caption)
                    .foregroundStyle(.black.opacity(0.56))
                    .accessibilityLabel(String(localized: "Original currency unknown", table: "TripExpenseExport"))
            }
            if let amount = receipt.amount {
                AppCurrencyAmountLabel(
                    amount: amount,
                    currencyCode: receipt.currencyCode,
                    font: .system(size: 16, weight: .bold),
                    fontSize: 16,
                    color: .black,
                    minimumFractionDigits: 2
                )
            } else {
                Text(receipt.currencyCode + " • " + String(localized: "Original amount unavailable", table: "TripExpenseExport"))
                    .font(.caption.weight(.bold))
            }
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }

    private var categoryAndDateRow: some View {
        HStack(spacing: 8) {
            Text(expense.categoryDisplayTitle)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(expense.categoryTintColor)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Capsule().fill(expense.categoryBackgroundTint))

            Text(AppDateFormatting.dateString(from: expense.date, dateStyle: .medium))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.black.opacity(0.58))
                .lineLimit(1)
                .layoutPriority(1)
        }
    }

    private var payerAndSharersRow: some View {
        HStack(spacing: 6) {
            let payer = participants.first { $0.id == expense.paidById }
            TripPlannerAvatarView(
                name: payer?.name ?? expense.paidByName,
                username: payer?.username ?? expense.paidByUsername ?? "",
                avatarURL: payer?.avatarURL,
                size: 22
            )
            .accessibilityHidden(true)

            Text(String(localized: "trip_planner.expenses.paid_by") + " " + (payer?.firstName ?? expense.paidByName))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.black.opacity(0.74))
                .lineLimit(1)

            Spacer(minLength: 2)

            if !expense.otherParticipantShares.isEmpty {
                TripPlannerExpenseSharedAvatars(
                    shares: expense.otherParticipantShares,
                    participants: participants
                )
            }
        }
    }
}

private struct TripPlannerExpenseSharedAvatars: View {
    let shares: [TripPlannerExpenseShare]
    let participants: [TripPlannerExpenseParticipant]

    private let visibleLimit = 3

    var body: some View {
        HStack(spacing: 5) {
            Text(String(localized: "With", table: "TripExpenseExport"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.black.opacity(0.56))
                .lineLimit(1)
            HStack(spacing: 2) {
                ForEach(Array(shares.prefix(visibleLimit))) { share in
                    avatar(for: share)
                }
                if shares.count > visibleLimit {
                    Text("+\(shares.count - visibleLimit)")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.black.opacity(0.72))
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(Color.white))
                        .overlay(Circle().stroke(Color.black.opacity(0.08), lineWidth: 1))
                }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(String(localized: "trip_planner.expenses.shared_by")))
        .accessibilityValue(shares.map { share in
            let name = participants.first { $0.id == share.participantId }?.name ?? share.participantName
            let status = share.isPaid ? String(localized: "trip_planner.expenses.settled_up") : String(localized: "trip_planner.expenses.stats.unpaid_balances")
            return "\(name), \(status)"
        }.joined(separator: "; "))
    }

    private func avatar(for share: TripPlannerExpenseShare) -> some View {
        let participant = participants.first { $0.id == share.participantId }
        return TripPlannerAvatarView(
            name: participant?.name ?? share.participantName,
            username: participant?.username ?? share.participantUsername ?? "",
            avatarURL: participant?.avatarURL,
            size: 26
        )
        .overlay(Circle().stroke(Color.white, lineWidth: 1.5))
        .overlay(alignment: .bottomTrailing) {
            Image(systemName: share.isPaid ? "checkmark" : "clock")
                .font(.system(size: 7, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 12, height: 12)
                .background(Circle().fill(share.isPaid ? Color(red: 0.12, green: 0.50, blue: 0.25) : Color(red: 0.69, green: 0.36, blue: 0.14)))
                .overlay(Circle().stroke(Color.white, lineWidth: 1))
        }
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
                            usdAmount: item.amount,
                            requestedCurrencyCode: currencyCode,
                            snapshot: currencyPreferenceStore.tripExchangeRateSnapshot,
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
                    usdAmount: totalSpent,
                    requestedCurrencyCode: currencyCode,
                    snapshot: currencyPreferenceStore.tripExchangeRateSnapshot,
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
            participantIds: participantIds, participantNames: participantNames, shares: updated,
            accommodationNightKeys: accommodationNightKeys)
    }

    var otherParticipantShares: [TripPlannerExpenseShare] {
        shares.filter { $0.participantId != paidById }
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
        let display = CurrencyConversion.displayFromUSD(amount, to: currencyCode, snapshot: snapshot)
        return AppCurrencyFormatter.string(
            amount: display.amount,
            currencyCode: display.currencyCode,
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
    let countries: [Country]
    let startDate: Date?
    let weights: ScoreWeights
    let preferredMonth: Int
    let isGroupTrip: Bool

    private var selectedMonth: Int {
        guard let startDate else { return preferredMonth }
        return Calendar.current.component(.month, from: startDate)
    }

    private var tripScore: Int? {
        let effectiveWeights: ScoreWeights = isGroupTrip ? .default : weights
        let values = countries.map {
            $0.applyingOverallScore(using: effectiveWeights, selectedMonth: selectedMonth).score
        }
        .compactMap { $0 }
        guard !values.isEmpty else { return nil }
        return Int((Double(values.reduce(0, +)) / Double(values.count)).rounded())
    }

    var body: some View {
        TripPlannerOverviewToolRow(
            title: String(localized: "trip_planner.workspace.insights"),
            systemImage: "chart.bar.xaxis",
            subtitle: String(localized: "trip_planner.stats.overall_score")
        ) {
            if let tripScore {
                ScorePill(score: tripScore)
            } else {
                Text("trip_planner.stats.na")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.ink)
            }
        }
    }
}

private struct TripPlannerTripScoreBreakdownView: View {
    @ObservedObject var tripStore: TripPlannerStore
    let tripID: UUID
    let passportPreferences: PassportPreferences
    let countries: [Country]
    @State private var freshCountries: [Country]?
    @State private var freshLanguageScores: [String: Int]?
    private var liveTrip: TripPlannerTrip? { tripStore.trips.first { $0.id == tripID } }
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
                Theme.titleBanner(String(localized: "trip_planner.workspace.insights"))

                ScrollView {
                    VStack(spacing: 18) {
                        TripPlannerStatsSection(
                                countries: freshCountries ?? countries,
                                startDate: liveTrip == nil ? startDate : liveTrip?.startDate,
                                endDate: liveTrip == nil ? endDate : liveTrip?.endDate,
                                tripDayPlans: liveTrip?.dayPlans ?? tripDayPlans,
                                weights: weights,
                                preferredMonth: preferredMonth,
                                isGroupTrip: isGroupTrip,
                                travelerCount: travelerCount,
                                currencyCode: currencyCode,
                                passportLabel: passportLabel,
                                groupLanguageScoresByCountry: freshLanguageScores ?? groupLanguageScoresByCountry,
                                groupVisaNeeds: groupVisaNeeds
                        )
                    }
                    .padding(.horizontal, Theme.pageHorizontalInset)
                    .padding(.top, 18)
                    .padding(.bottom, 32)
                }
                .floatingDockViewport()
                .scrollIndicators(.hidden)
            }
        }
        .pageRefresh(scope: tripID.uuidString) {
            await tripStore.refresh()
            let viewer = SupabaseManager.shared.currentUserId
            let ids = liveTrip?.countryIds ?? countries.map(\.id)
            let members = Set((liveTrip?.friends.map(\.id) ?? []) + [viewer, liveTrip?.ownerId].compactMap { $0 })
            let context = await TripPlannerTravelerScoreContext.fetch(ids: members)
            let scores = await TripPlannerTravelerScoreContext.scores(ids: ids, languages: context.profiles.values.flatMap(\.languages), group: members.count > 1)
            guard !Task.isCancelled, SupabaseManager.shared.currentUserId == viewer else { return }
            if let scores, liveTrip != nil { freshLanguageScores = scores }
            if let fresh = await CountryAPI.refreshCountriesIfNeeded(minInterval: 0, includingRestrictedTerritories: true) {
                let selected = ids.compactMap { id in
                    fresh.first(where: { $0.id == id }) ?? countries.first(where: { $0.id == id })
                }
                let preferences = viewer.flatMap { context.passports[$0] } ?? passportPreferences
                freshCountries = await VisaRequirementsStore.shared.hydrate(
                    countries: selected,
                    passportCountryCodes: preferences.nationalityCountryCodes,
                    fallbackPassportCountryCode: preferences.effectivePassportCountryCode
                )
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .tripPlannerNavigationChrome { EmptyView() }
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
            $0.applyingLanguageScore(groupLanguageScoresByCountry[$0.id]).applyingOverallScore(using: effectiveWeights, selectedMonth: selectedMonth)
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
            if let overall = categoryAverages.first {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("trip_planner.stats.overall_score")
                                .font(.headline)
                                .foregroundStyle(Theme.ink)
                            Text(isGroupTrip ? String(localized: "trip_planner.stats.group_score_hint") : overall.subtitle)
                                .font(.caption)
                                .foregroundStyle(Theme.ink.opacity(0.7))
                        }
                        Spacer()
                        if let score = overall.score {
                            ScorePill(score: score)
                                .scaleEffect(1.15)
                                .padding(5)
                        } else {
                            Text("trip_planner.stats.na")
                                .foregroundStyle(Theme.ink)
                        }
                    }
                    .padding(.vertical, 12)
                    ForEach(Array(categoryAverages.dropFirst().enumerated()), id: \.offset) { _, metric in
                        Rectangle().fill(Theme.ink.opacity(0.12)).frame(height: 1 / UIScreen.main.scale)
                        HStack(alignment: .center, spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(metric.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Theme.ink)
                                Text(metric.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(Theme.ink.opacity(0.72))
                            }
                            Spacer(minLength: 8)
                            if let score = metric.score {
                                ScorePill(score: score)
                            } else {
                                Text("trip_planner.stats.na")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(Theme.ink)
                            }
                        }
                        .padding(.vertical, 10)
                    }
                }
                .padding(.horizontal, 16)
                .background(Theme.listCardBackground(corner: 24))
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
                            usdAmount: Double(estimatedTripCostPerPerson),
                            requestedCurrencyCode: currencyCode,
                            snapshot: currencyPreferenceStore.tripExchangeRateSnapshot,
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
                            usdAmount: Double(averageDailySpend),
                            requestedCurrencyCode: currencyCode,
                            snapshot: currencyPreferenceStore.tripExchangeRateSnapshot,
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
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 104, maxHeight: .infinity, alignment: .topLeading)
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
                        usdAmount: line.amount,
                        requestedCurrencyCode: currencyCode,
                        snapshot: currencyPreferenceStore.tripExchangeRateSnapshot,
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
                    usdAmount: totalAmount,
                    requestedCurrencyCode: currencyCode,
                    snapshot: currencyPreferenceStore.tripExchangeRateSnapshot,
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

@MainActor
private enum TripPlannerTravelerScoreContext {
    static func fetch(ids: Set<UUID>) async -> (profiles: [UUID: Profile], passports: [UUID: PassportPreferences]) {
        let service = ProfileService(supabase: SupabaseManager.shared)
        var profiles: [UUID: Profile] = [:]
        var passports: [UUID: PassportPreferences] = [:]
        await withTaskGroup(of: (UUID, Profile?, PassportPreferences?).self) { group in
            for id in ids {
                group.addTask { @MainActor in
                    async let profile = try? service.fetchMyProfile(userId: id, useCache: false)
                    async let passport = try? service.fetchPassportPreferences(userId: id)
                    let (person, preferences) = await (profile, passport)
                    return (id, person ?? service.cachedProfile(userId: id), preferences ?? service.cachedPassportPreferences(userId: id))
                }
            }
            for await (id, profile, passport) in group {
                profiles[id] = profile
                passports[id] = passport
            }
        }
        return (profiles, passports)
    }

    static func scores(ids: [String], languages: [Profile.LanguageJSON], group: Bool) async -> [String: Int]? {
        guard !languages.isEmpty else { return [:] }
        guard let catalog = await CountryLanguageScoreCatalog.shared.load() else { return nil }
        return Dictionary(ids.compactMap { id -> (String, Int)? in
            guard let coverage = catalog[id], let score = CountryLanguageScoreCatalog.score(languages, coverage: coverage, group: group) else { return nil }
            return (id, score)
        }, uniquingKeysWith: { first, _ in first })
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
    @State private var openingTrip = false
    @State private var showsOpenError = false
    // Explicit actor isolation avoids reflecting Swift 6.2 nonisolated async
    // function metadata on older SwiftUI runtimes (e.g. iOS 17.5).
    let onOpen: @MainActor (UUID) async -> Bool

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
                                    Task {
                                        openingTrip = true
                                        defer { openingTrip = false }
                                        if await onOpen(entry.trip.id) {
                                            inbox.markSeen(tripId: entry.trip.id)
                                        } else {
                                            showsOpenError = true
                                        }
                                    }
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
                                .disabled(openingTrip)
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
                                    openingTrip = true
                                    defer { openingTrip = false }
                                    if await onOpen(entry.tripId) {
                                        await inbox.markExpenseSeen(id: entry.id)
                                    } else {
                                        showsOpenError = true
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
                            .disabled(openingTrip)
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
            .pageRefresh { await inbox.refresh() }
            .alert("Couldn’t open trip", isPresented: $showsOpenError) {
                Button("OK", role: .cancel) { }
            } message: {
                Text("Refresh your connection and try again to view the latest expenses.")
            }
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
            if !title.isEmpty || !subtitle.isEmpty {
                VStack(alignment: .leading, spacing: subtitle.isEmpty ? 0 : 4) {
                    if !title.isEmpty {
                        Text(title)
                            .font(.headline.weight(.bold))
                            .foregroundStyle(Theme.ink)
                    }

                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundStyle(Theme.ink.opacity(0.76))
                    }
                }
            }

            content
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.listCardBackground())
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
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: subtitle.isEmpty ? 0 : 4) {
                    Text(title)
                        .font(.headline.weight(.bold))
                        .foregroundStyle(Theme.ink)
                        .fixedSize(horizontal: false, vertical: true)

                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundStyle(Theme.ink.opacity(0.76))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.forward")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.ink.opacity(0.72))
                    .accessibilityHidden(true)
            }

            content
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.listCardBackground())
        .contentShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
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
    var avatarSize: CGFloat = 36
    var visibleLimit: Int = 5

    var body: some View {
        HStack(spacing: -10) {
            ForEach(Array(travelers.prefix(visibleLimit).enumerated()), id: \.element.id) { index, traveler in
                TripPlannerAvatarView(
                    name: traveler.name,
                    username: traveler.username,
                    avatarURL: traveler.avatarURL,
                    size: avatarSize
                )
                .overlay(
                    Circle()
                        .stroke(Color(red: 0.97, green: 0.94, blue: 0.88), lineWidth: 2)
                )
                .zIndex(Double(travelers.count - index))
            }

            if travelers.count > visibleLimit {
                Text("+\(travelers.count - visibleLimit)")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.black.opacity(0.7))
                    .frame(width: avatarSize, height: avatarSize)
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
                        image.resizable().scaledToFill()
                    } else {
                        fallbackAvatar
                    }
                }
                .processors([ImageProcessors.Resize(size: CGSize(width: 120, height: 120))])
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
        case .friendMap(let routeUserId):
            FriendMapView(userID: routeUserId)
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
    static func countries(for ids: [String]) -> [Country] {
        // Resolve against the current catalog, not a once-initialized snapshot
        // that can remain empty for the entire process after a cold launch.
        let countriesByID = Dictionary((CountryAPI.loadCachedCountries(includingRestrictedTerritories: true) ?? []).map { ($0.id.uppercased(), $0) }, uniquingKeysWith: { first, _ in first })
        return ids.map { id in
            let normalizedID = id.uppercased()
            if let country = countriesByID[normalizedID] {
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
    var compact = false
    @State private var loggedSuggestionSignature: String?

    private var decimalSeparator: String {
        Locale.current.decimalSeparator ?? "."
    }

    private var normalizedSuggestedCurrencyCodes: [String] {
        var seen = Set<String>()
        return ([currencySelection?.wrappedValue] + suggestedCurrencyCodes).compactMap { rawCode in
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
            if !title.isEmpty {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.black.opacity(0.72))
            }

            HStack(spacing: compact ? 5 : 8) {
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
                                .font(.system(size: compact ? 14 : 18, weight: .semibold))
                        }
                        .foregroundStyle(.black)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(compact ? 5 : 8)
                        .background(Color.black.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                        .accessibilityLabel("Selected currency: \(AppCurrencyCatalog.displayName(for: currencyCode)), \(currencyCode)")
                    }
                    .buttonStyle(.plain)
                } else {
                    Text("\(currencyCode) \(AppCurrencyCatalog.symbol(for: currencyCode))")
                        .font(.system(size: compact ? 14 : 18, weight: .semibold))
                        .foregroundStyle(.black)
                }

                TextField(placeholder, text: $text)
                    .keyboardType(.decimalPad)
                    .textFieldStyle(.plain)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.black)
                    .multilineTextAlignment(compact ? .trailing : .leading)
                    .frame(minWidth: compact ? 42 : 0, maxWidth: .infinity, alignment: compact ? .trailing : .leading)
                    .accessibilityLabel("Amount in \(currencyCode)")
                    .onChange(of: text) { _, newValue in
                        let sanitized = sanitizedCurrencyText(from: newValue)
                        if sanitized != newValue {
                            text = sanitized
                        }
                    }
            }
            .padding(.horizontal, compact ? 8 : 14)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.white.opacity(0.78))
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            if !compact {
                Text(AppCurrencyCatalog.displayName(for: currencyCode))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.black.opacity(0.65))
            }
        }
        .onAppear {
            logSuggestedCurrenciesIfNeeded(context: "appear")
        }
        .onChange(of: normalizedSuggestedCurrencyCodes) { _, _ in
            logSuggestedCurrenciesIfNeeded(context: "change")
        }
    }

    private func currencyMenuButton(code: String, currencySelection: Binding<String>) -> some View {
        Button {
            currencySelection.wrappedValue = code
        } label: {
            if currencySelection.wrappedValue == code {
                Label("\(code) \(AppCurrencyCatalog.symbol(for: code)) • \(AppCurrencyCatalog.displayName(for: code))", systemImage: "checkmark")
            } else {
                Text("\(code) \(AppCurrencyCatalog.symbol(for: code)) • \(AppCurrencyCatalog.displayName(for: code))")
            }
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
