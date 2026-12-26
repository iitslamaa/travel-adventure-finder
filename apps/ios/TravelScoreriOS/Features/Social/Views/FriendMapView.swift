import SwiftUI
import Combine
import MapKit
import Supabase
import Nuke
import NukeUI

// The three layers are exclusive: compare one travel signal at a time.
private enum FriendMapLayer: String, CaseIterable, Identifiable {
    case visited, bucket, home
    var id: String { rawValue }

    var title: String {
        switch self {
        case .visited: String(localized: "country_detail.friends.visited")
        case .bucket: String(localized: "country_detail.friends.bucket_list")
        case .home: String(localized: "country_detail.friends.from_here")
        }
    }

    var mapTitle: String {
        switch self {
        case .home: String(localized: "social.map.roots")
        default: title
        }
    }

    var tint: UIColor {
        switch self {
        case .visited: UIColor(red: 0.15, green: 0.50, blue: 0.40, alpha: 1)
        case .bucket: UIColor(red: 0.20, green: 0.42, blue: 0.69, alpha: 1)
        case .home: UIColor(red: 0.77, green: 0.43, blue: 0.22, alpha: 1)
        }
    }
}

private struct FriendMapMembership: Decodable {
    let userID: UUID
    let countryID: String
    enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case countryID = "country_id"
    }
}

private struct FriendMapSnapshot {
    let friendIDs: Set<UUID>
    var friendCount: Int { friendIDs.count }
    let userID: UUID
    let byLayer: [FriendMapLayer: [String: [Profile]]]

    func people(layer: FriendMapLayer, includeSelf: Bool) -> [String: [Profile]] {
        let grouped = byLayer[layer] ?? [:]
        guard !includeSelf else { return grouped }
        return grouped.compactMapValues { people in
            let friends = people.filter { $0.id != userID }
            return friends.isEmpty ? nil : friends
        }
    }

    func people(in code: String, layer: FriendMapLayer, includeSelf: Bool) -> [Profile] {
        (byLayer[layer]?[code] ?? []).filter { includeSelf || $0.id != userID }
    }
}

@MainActor
private final class FriendMapModel: ObservableObject {
    @Published private(set) var snapshot: FriendMapSnapshot?
    @Published private(set) var countries: [String: Country] = [:]
    @Published private(set) var isLoading = false
    @Published private(set) var failed = false

    private let friendService = FriendService()
    private let profileService = ProfileService(supabase: .shared)

    func refresh(userID: UUID) async {
        guard !isLoading else { return }
        guard SupabaseManager.shared.currentUserId == userID else {
            snapshot = nil
            countries = [:]
            return
        }
        isLoading = true
        failed = false
        defer { isLoading = false }

        if countries.isEmpty, let cached = CountryAPI.loadCachedCountries() {
            countries = Self.countryLookup(cached)
        }

        // Membership uses exactly the same RLS-protected tables as country
        // detail. Never request all users or rely on a client-only privacy filter.
        async let freshCountries = CountryAPI.fetchCountries()
        do {
            async let ownProfile = try? profileService.fetchMyProfile(userId: userID, useCache: false)
            let friends = try await friendService.fetchFriends(for: userID, forceRefresh: true)
            let ids = Set(friends.map(\.id)).subtracting([userID])
            try Task.checkCancellation()
            guard SupabaseManager.shared.currentUserId == userID else { return }
            if let snapshot, snapshot.friendIDs != ids || snapshot.userID != userID {
                // Do not keep stale information from a removed friend if a
                // subsequent membership request fails.
                self.snapshot = nil
            }
            let membershipIDs = Array(ids.union([userID])).sorted { $0.uuidString < $1.uuidString }
            async let visited = fetchMembership(in: "user_traveled", ids: membershipIDs)
            async let bucket = fetchMembership(in: "user_bucket_list", ids: membershipIDs)
            let (visitedRows, bucketRows, fetchedSelf) = try await (visited, bucket, ownProfile)
            try Task.checkCancellation()
            guard SupabaseManager.shared.currentUserId == userID else { return }

            var profiles = Dictionary(friends.filter { ids.contains($0.id) }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            if let me = fetchedSelf ?? profileService.cachedProfile(userId: userID), me.id == userID {
                profiles[userID] = me
            } else {
                // Preserve friends' results while allowing a retry for your own profile.
                failed = true
            }
            let homes = profiles.values.flatMap { profile in
                profile.homeCountryCodes.map { FriendMapMembership(userID: profile.id, countryID: $0) }
            }
            snapshot = FriendMapSnapshot(friendIDs: ids, userID: userID, byLayer: [
                .visited: Self.group(visitedRows, profiles: profiles, userID: userID),
                .bucket: Self.group(bucketRows, profiles: profiles, userID: userID),
                .home: Self.group(homes, profiles: profiles, userID: userID)
            ])
        } catch {
            if !Task.isCancelled, SupabaseManager.shared.currentUserId == userID { failed = true }
        }

        if let fresh = try? await freshCountries, !Task.isCancelled,
           SupabaseManager.shared.currentUserId == userID {
            countries = Self.countryLookup(fresh)
        }
    }

    private func fetchMembership(in table: String, ids: [UUID]) async throws -> [FriendMapMembership] {
        guard !ids.isEmpty else { return [] }
        var result: [FriendMapMembership] = []
        // Bound URL length and paginate deterministically; a popular friend
        // group can easily exceed PostgREST's default 1,000-row cap.
        let batchSize = 30
        let pageSize = 500
        for start in stride(from: 0, to: ids.count, by: batchSize) {
            let batch = ids[start..<min(start + batchSize, ids.count)].map(\.uuidString)
            var offset = 0
            while true {
                try Task.checkCancellation()
                let response: PostgrestResponse<[FriendMapMembership]> = try await SupabaseManager.shared.client
                    .from(table)
                    .select("user_id,country_id")
                    .in("user_id", values: batch)
                    .order("user_id", ascending: true)
                    .order("country_id", ascending: true)
                    .range(from: offset, to: offset + pageSize - 1)
                    .execute()
                result.append(contentsOf: response.value)
                if response.value.count < pageSize { break }
                offset += response.value.count
            }
        }
        return result
    }

    private static func countryLookup(_ countries: [Country]) -> [String: Country] {
        Dictionary(countries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private static func group(_ rows: [FriendMapMembership], profiles: [UUID: Profile], userID: UUID) -> [String: [Profile]] {
        var idsByCountry: [String: Set<UUID>] = [:]
        for row in rows {
            let code = row.countryID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard code.count == 2, code.allSatisfy(\.isLetter),
                  !RestrictedTerritoryCatalog.contains(code), profiles[row.userID] != nil else { continue }
            idsByCountry[code, default: []].insert(row.userID)
        }
        return idsByCountry.mapValues { ids in
            ids.compactMap { profiles[$0] }.sorted {
                // Keep a friend's photo as the representative when both
                // you and friends appear in the same country.
                if ($0.id == userID) != ($1.id == userID) { return $1.id == userID }
                let comparison = $0.tripDisplayName.localizedCaseInsensitiveCompare($1.tripDisplayName)
                return comparison == .orderedSame ? $0.id.uuidString < $1.id.uuidString : comparison == .orderedAscending
            }
        }
    }
}

struct FriendMapView: View {
    let userID: UUID
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var socialNav: SocialNavigationController
    @EnvironmentObject private var weightsStore: ScoreWeightsStore
    @StateObject private var model = FriendMapModel()
    @State private var layer: FriendMapLayer = .visited
    @State private var includeSelf = true
    @State private var mapLoaded = false
    @State private var selected: CountrySelection?
    @State private var pendingRoute: SocialRoute?

    private struct CountrySelection: Identifiable {
        let id: String
        let layer: FriendMapLayer
    }

    private var activePeople: [String: [Profile]] {
        // Membership comes from the authorized snapshot; display geometry
        // independently of the asynchronously refreshed score catalog.
        // Restricted locations were already removed by the model.
        model.snapshot?.people(layer: layer, includeSelf: includeSelf) ?? [:]
    }

    var body: some View {
        VStack(spacing: 10) {
            ZStack(alignment: .topLeading) {
                Theme.titleBanner(String(localized: "social.map.title"))
                Button { dismiss() } label: {
                    ZStack {
                        Theme.chromeIconButtonBackground(size: 44)
                        Image(systemName: "chevron.left")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.black)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("common.back"))
                .padding(.leading, 16)
                .padding(.top, 12)
            }

            layerPicker
                .padding(.horizontal, 16)

            ZStack(alignment: .top) {
                FriendTravelMap(
                    layer: layer,
                    people: activePeople,
                    isLoaded: $mapLoaded,
                    onSelect: { code in
                        guard model.countries[code] != nil || activePeople[code] != nil else { return }
                        selected = CountrySelection(id: code, layer: layer)
                    }
                )
                VStack {
                    HStack {
                        Spacer(minLength: 0)
                        includeSelfButton
                    }
                    Spacer(minLength: 0)
                    HStack {
                        Spacer(minLength: 0)
                        Link(destination: URL(string: "https://iitslamaa.github.io/travel-adventure-finder/map-boundary-credits.html")!) {
                            Text(verbatim: "© OpenStreetMap · geoBoundaries · ABS")
                        }
                            .font(.caption2)
                            .foregroundStyle(Theme.ink)
                            .padding(5)
                            .background(Theme.controlPaper, in: Capsule())
                    }
                }
                .padding(10)

                if !mapLoaded || (model.isLoading && model.snapshot == nil) {
                    ProgressView()
                        .padding(14)
                        .background(Theme.controlPaper, in: Capsule())
                        .padding(12)
                        .padding(.top, 48)
                        .allowsHitTesting(false)
                } else if model.failed {
                    Button {
                        Task { await model.refresh(userID: userID) }
                    } label: {
                        Label("common.retry", systemImage: "arrow.clockwise")
                            .font(.subheadline.weight(.semibold))
                            .padding(12)
                            .background(Theme.controlPaper, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(12)
                    .padding(.top, 48)
                } else if let snapshot = model.snapshot, activePeople.isEmpty {
                    Text(snapshot.friendCount == 0 && !includeSelf
                         ? String(localized: "country_detail.friends.unlock_signals")
                         : String(localized: "country_detail.friends.nobody_yet"))
                        .font(.subheadline.weight(.medium))
                        .multilineTextAlignment(.center)
                        .padding(12)
                        .background(Theme.controlPaper, in: RoundedRectangle(cornerRadius: 14))
                        .padding(12)
                        .padding(.top, 48)
                        .allowsHitTesting(false)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 22))
            .overlay(RoundedRectangle(cornerRadius: 22).stroke(.white.opacity(0.55), lineWidth: 1))
            .padding(.horizontal, 16)
            .frame(maxHeight: .infinity)
            .floatingDockViewport()
        }
        .background(Theme.pageBackground("travel3").ignoresSafeArea())
        .navigationBarBackButtonHidden()
        .toolbar(.hidden, for: .navigationBar)
        .pageRefresh(scope: userID.uuidString, showsButton: true) {
            await model.refresh(userID: userID)
        }
        .sheet(item: $selected, onDismiss: {
            if let route = pendingRoute {
                pendingRoute = nil
                socialNav.push(route)
            }
        }) { selection in
            let country = model.countries[selection.id].map { weightsStore.scoredCountry($0) }
            FriendMapCountrySheet(
                code: selection.id,
                country: country,
                snapshot: model.snapshot,
                layer: selection.layer,
                includeSelf: includeSelf,
                onOpen: { route in
                    pendingRoute = route
                    selected = nil
                }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }

    private var includeSelfButton: some View {
        Button {
            includeSelf.toggle()
        } label: {
            Label("social.map.include_me", systemImage: includeSelf ? "checkmark.circle.fill" : "circle")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(includeSelf ? Color(uiColor: layer.tint) : Theme.ink)
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(Theme.controlPaper, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(includeSelf ? .isSelected : [])
    }

    private var layerPicker: some View {
        HStack(spacing: 4) {
            ForEach(FriendMapLayer.allCases) { option in
                Button {
                    layer = option
                } label: {
                    Text(option.mapTitle)
                        .font(.subheadline.weight(layer == option ? .semibold : .medium))
                        .multilineTextAlignment(.center)
                        .minimumScaleFactor(0.86)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 6)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(layer == option ? .white : Theme.ink)
                        .background {
                            if layer == option {
                                RoundedRectangle(cornerRadius: 12).fill(Color(uiColor: option.tint))
                            }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(layer == option ? .isSelected : [])
            }
        }
        .padding(4)
        .background(Theme.controlPaper, in: RoundedRectangle(cornerRadius: 16))
    }
}

private struct FriendMapCountrySheet: View {
    let code: String
    let country: Country?
    let snapshot: FriendMapSnapshot?
    let layer: FriendMapLayer
    let includeSelf: Bool
    let onOpen: (SocialRoute) -> Void
    @Environment(\.dismiss) private var dismiss

    private var name: String {
        country?.localizedDisplayName ?? Locale.current.localizedString(forRegionCode: code) ?? code
    }

    private var people: [Profile] {
        snapshot?.people(in: code, layer: layer, includeSelf: includeSelf) ?? []
    }

    private var countryHeading: some View {
        HStack(spacing: 12) {
            Text(code.flagEmoji)
                .font(.largeTitle)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(name)
                    .font(.title2.weight(.bold))
                    .fixedSize(horizontal: false, vertical: true)
                if let region = country?.localizedRegionLabel {
                    Text(region)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 4)
            if let score = country?.score {
                ScorePill(score: score)
                    .scaleEffect(1.18)
                    .padding(5)
            }
            if country != nil {
                Image(systemName: "chevron.right")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
    }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if let country {
                    Button { onOpen(.country(country)) } label: {
                        countryHeading
                    }
                    .buttonStyle(.plain)
                } else {
                    countryHeading
                }
            }
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 20)
            .padding(.top, 22)
            .padding(.bottom, 10)

            // The map already owns the layer selector. The sheet is a
            // focused drill-down, not a second version of that navigation.
            HStack(spacing: 6) {
                Text(layer.title)
                    .font(.subheadline.weight(.semibold))
                Text("·")
                    .accessibilityHidden(true)
                Text(AppNumberFormatting.integerString(people.count))
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                Spacer(minLength: 0)
            }
            .foregroundStyle(Color(uiColor: layer.tint))
            .accessibilityElement(children: .combine)
            .padding(.horizontal, 20)
            .padding(.top, 10)
            .padding(.bottom, 6)

            List {
                if people.isEmpty {
                    Text("country_detail.friends.nobody_yet")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .listRowBackground(Theme.controlPaper)
                        .listRowInsets(EdgeInsets(top: 12, leading: 20, bottom: 12, trailing: 20))
                        .listRowSeparator(.hidden)
                } else {
                    ForEach(people) { profile in
                        Button { onOpen(.profile(profile.id)) } label: {
                            HStack(spacing: 12) {
                                LazyImage(url: profile.avatarUrl.flatMap(URL.init(string:))) { state in
                                    if let image = state.image {
                                        image.resizable().scaledToFill()
                                    } else {
                                        Image(systemName: "person.crop.circle.fill")
                                            .resizable().foregroundStyle(.gray)
                                    }
                                }
                                .processors([ImageProcessors.Resize(size: CGSize(width: 104, height: 104))])
                                .frame(width: 44, height: 44)
                                .clipShape(Circle())
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(profile.tripDisplayName).font(.body.weight(.medium))
                                    Text("@\(profile.username)").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            }
                            .foregroundStyle(Theme.ink)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(Theme.controlPaper)
                        .listRowInsets(EdgeInsets(top: 8, leading: 20, bottom: 8, trailing: 20))
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }
        .background(Theme.controlPaper.ignoresSafeArea())
        .accessibilityAction(.escape) { dismiss() }
    }
}

// A dedicated social renderer, with the same bundled country outlines and
// muted Apple map as Discover/Profile. Changes here never affect score maps.
private struct FriendTravelMap: UIViewRepresentable {
    let layer: FriendMapLayer
    let people: [String: [Profile]]
    @Binding var isLoaded: Bool
    let onSelect: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.mapType = .mutedStandard
        map.showsBuildings = false
        map.pointOfInterestFilter = .excludingAll
        map.isRotateEnabled = false
        map.isPitchEnabled = false
        map.showsCompass = false
        map.delegate = context.coordinator
        map.register(FriendCountryAnnotationView.self, forAnnotationViewWithReuseIdentifier: "friend-country")
        map.register(MKMarkerAnnotationView.self, forAnnotationViewWithReuseIdentifier: "friend-cluster")

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap(_:)))
        tap.delegate = context.coordinator
        tap.cancelsTouchesInView = false
        map.addGestureRecognizer(tap)
        let coordinator = context.coordinator
        coordinator.map = map

        DispatchQueue.global(qos: .userInitiated).async {
            let overview = WorldGeoJSONLoader.socialMapGeometry().filter {
                guard let code = $0.isoCode else { return false }
                return !RestrictedTerritoryCatalog.contains(code)
            }
            // Build anchors and geometry off the main thread once for this map.
            let anchors = WorldGeoJSONLoader.cachedSocialMapAnchors()
            DispatchQueue.main.async {
                guard coordinator.map === map, map.delegate != nil else { return }
                coordinator.install(overview, anchors: anchors, on: map)
                isLoaded = true
            }
        }
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        context.coordinator.onSelect = onSelect
        context.coordinator.update(layer: layer, people: people, on: map)
    }

    static func dismantleUIView(_ map: MKMapView, coordinator: Coordinator) {
        map.delegate = nil
        coordinator.map = nil
    }

    final class Coordinator: NSObject, MKMapViewDelegate, UIGestureRecognizerDelegate {
        weak var map: MKMapView?
        var onSelect: ((String) -> Void)?
        private var geometry: [CountryPolygon] = []
        private var coordinates: [String: CLLocationCoordinate2D] = [:]
        private var displayedMarkers: [String: FriendCountryAnnotation] = [:]
        private var displayedOverlays: [String: [CountryPolygon]] = [:]
        private var geometryByCountry: [String: [CountryPolygon]] = [:]
        private weak var lastActivatedMarker: NSObject?
        private var lastMarkerActivation: TimeInterval = 0
        private var layer: FriendMapLayer = .visited
        private var people: [String: [Profile]] = [:]
        private var signature: [String: [String]] = [:]
        private var lastSettledMapWidth: Double?

        func install(_ polygons: [CountryPolygon], anchors: [String: CLLocationCoordinate2D], on map: MKMapView) {
            geometry = polygons
            geometryByCountry = Dictionary(grouping: polygons, by: { $0.isoCode ?? "" })
            coordinates = anchors
            // Set the initial camera once before installing annotations. Native
            // clustering then follows the camera without tearing down views.
            map.setRegion(MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: 13, longitude: 0),
                span: MKCoordinateSpan(latitudeDelta: 146, longitudeDelta: 360)
            ), animated: false)
            lastSettledMapWidth = map.visibleMapRect.width
            updateOverlays(on: map, restyle: false)
            updateMarkers(on: map)
        }

        func update(layer: FriendMapLayer, people: [String: [Profile]], on map: MKMapView) {
            let next = people.mapValues { $0.map { "\($0.id):\($0.avatarUrl ?? "")" } }
            guard next != signature || self.layer != layer else { return }
            let layerChanged = self.layer != layer
            signature = next
            self.layer = layer
            self.people = people
            updateOverlays(on: map, restyle: layerChanged)
            updateMarkers(on: map)
        }

        private func updateOverlays(on map: MKMapView, restyle: Bool) {
            let wanted = Set(people.keys)
            let removed = Set(displayedOverlays.keys).subtracting(wanted)
            let oldOverlays = removed.flatMap { displayedOverlays.removeValue(forKey: $0) ?? [] }
            if !oldOverlays.isEmpty { map.removeOverlays(oldOverlays) }
            var newOverlays: [CountryPolygon] = []
            for code in wanted.sorted() {
                if let existing = displayedOverlays[code] {
                    if restyle {
                        for polygon in existing {
                            if let renderer = map.renderer(for: polygon) as? CountryLandOverlayRenderer {
                                style(renderer, polygon: polygon)
                                renderer.setNeedsDisplay()
                            }
                        }
                    }
                } else if let polygons = geometryByCountry[code] {
                    // Do not discard small countries. At world scale their
                    // photo is the locator, but zooming in must show the land.
                    displayedOverlays[code] = polygons
                    newOverlays.append(contentsOf: polygons)
                }
            }
            if !newOverlays.isEmpty { map.addOverlays(newOverlays, level: .aboveRoads) }
        }

        private func updateMarkers(on map: MKMapView) {
            let wanted = Set(people.keys)
            let removed = Set(displayedMarkers.keys).subtracting(wanted)
                .compactMap { displayedMarkers.removeValue(forKey: $0) }
            if !removed.isEmpty { map.removeAnnotations(removed) }
            var added: [FriendCountryAnnotation] = []
            for code in wanted.sorted() {
                guard let profiles = people[code], let first = profiles.first,
                      let coordinate = coordinates[code] else { continue }
                if let marker = displayedMarkers[code] {
                    let imageChanged = marker.representative.id != first.id || marker.representative.avatarUrl != first.avatarUrl
                    let changed = imageChanged || marker.count != profiles.count || marker.tint != layer.tint
                    marker.representative = first
                    marker.count = profiles.count
                    marker.tint = layer.tint
                    if changed, let view = map.view(for: marker) as? FriendCountryAnnotationView {
                        view.configure(marker)
                    }
                } else {
                    let marker = FriendCountryAnnotation(code: code, coordinate: coordinate, representative: first, count: profiles.count, tint: layer.tint)
                    displayedMarkers[code] = marker
                    added.append(marker)
                }
            }
            if !added.isEmpty { map.addAnnotations(added) }
            // Existing cluster views also need the new layer color, without
            // removing annotations or asking MapKit to reset its camera.
            for case let cluster as MKClusterAnnotation in map.annotations {
                if let view = map.view(for: cluster) as? MKMarkerAnnotationView {
                    configureCluster(view, cluster)
                }
            }
        }

        private func configureCluster(_ view: MKMarkerAnnotationView, _ cluster: MKClusterAnnotation) {
            view.clusteringIdentifier = nil
            view.markerTintColor = layer.tint
            view.glyphText = AppNumberFormatting.integerString(cluster.memberAnnotations.count)
            view.titleVisibility = .hidden
            view.subtitleVisibility = .hidden
            view.displayPriority = .required
            view.canShowCallout = false
        }

        private func style(_ renderer: CountryLandOverlayRenderer, polygon: CountryPolygon) {
            let highlighted = polygon.isoCode.flatMap { people[$0] }?.isEmpty == false
            renderer.fillColor = highlighted ? layer.tint.withAlphaComponent(0.34) : UIColor.clear
            renderer.strokeColor = highlighted ? layer.tint.withAlphaComponent(0.8) : UIColor.clear
            // Match the original fine outline; the custom renderer strokes
            // slightly wider than the native vector renderer at the same width.
            renderer.lineWidth = highlighted ? 0.65 : 0
            renderer.lineJoin = .round
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            guard let polygon = overlay as? CountryPolygon else { return MKOverlayRenderer(overlay: overlay) }
            let renderer = CountryLandOverlayRenderer(overlay: polygon)
            // Prepare the immutable path before MapKit can request tiles on
            // background rendering threads. Avoid lazy creation during draw.
            renderer.createPath()
            style(renderer, polygon: polygon)
            return renderer
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            let visible = mapView.visibleMapRect
            let width = visible.width
            guard width.isFinite, width > 0 else { return }
            let previous = lastSettledMapWidth
            lastSettledMapWidth = width
            // MapKit can retain a partially rasterized tile when the camera
            // changes zoom levels. Repaint existing visible paths once after
            // a meaningful zoom settles, never during a drag or ordinary pan.
            // Do not remove overlays, annotations, or touch the camera.
            guard let previous, abs(log(width / previous)) > 0.08 else { return }
            for polygon in displayedOverlays.values.joined() where polygon.boundingMapRect.intersects(visible) {
                mapView.renderer(for: polygon)?.setNeedsDisplay()
            }
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if let country = annotation as? FriendCountryAnnotation {
                guard let view = mapView.dequeueReusableAnnotationView(withIdentifier: "friend-country", for: country) as? FriendCountryAnnotationView else { return nil }
                view.configure(country)
                return view
            }
            if let cluster = annotation as? MKClusterAnnotation {
                guard let view = mapView.dequeueReusableAnnotationView(withIdentifier: "friend-cluster", for: cluster) as? MKMarkerAnnotationView else { return nil }
                configureCluster(view, cluster)
                return view
            }
            return nil
        }

        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            guard let annotation = view.annotation else { return }
            DispatchQueue.main.async { [weak self, weak mapView] in
                guard let self, let mapView else { return }
                mapView.deselectAnnotation(annotation, animated: false)
                self.activate(annotation, on: mapView)
            }
        }

        private func activate(_ annotation: MKAnnotation, on mapView: MKMapView) {
            // A MapKit selection and our map tap can be delivered for the
            // same touch. Handle that marker once rather than route twice.
            let now = ProcessInfo.processInfo.systemUptime
            if let marker = annotation as? NSObject {
                if lastActivatedMarker === marker, now - lastMarkerActivation < 0.3 { return }
                lastActivatedMarker = marker
                lastMarkerActivation = now
            }
            if let country = annotation as? FriendCountryAnnotation {
                onSelect?(country.code)
            } else if let cluster = annotation as? MKClusterAnnotation {
                let points = cluster.memberAnnotations.map { MKMapPoint($0.coordinate) }
                guard let first = points.first else { return }
                var rect = MKMapRect(x: first.x, y: first.y, width: 1, height: 1)
                for point in points.dropFirst() {
                    rect = rect.union(MKMapRect(x: point.x, y: point.y, width: 1, height: 1))
                }
                // Clusters can include microstates very close together.
                // A minimum fit rect avoids a zero-sized camera request.
                let minimum: Double = 1500
                rect = MKMapRect(x: rect.midX - max(rect.width, minimum) / 2,
                                 y: rect.midY - max(rect.height, minimum) / 2,
                                 width: max(rect.width, minimum), height: max(rect.height, minimum))
                mapView.setVisibleMapRect(rect, edgePadding: UIEdgeInsets(top: 72, left: 72, bottom: 72, right: 72), animated: true)
            }
        }

        @objc func tap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended, let map else { return }
            let location = gesture.location(in: map)
            // Marker views can include an internal glyph view which is not
            // reported as a descendant of MKAnnotationView. Prioritize the
            // visible marker over any country polygon behind its badge.
            let marker = map.annotations.compactMap { annotation -> (MKAnnotation, CGFloat)? in
                guard let view = map.view(for: annotation), !view.isHidden, view.alpha > 0 else { return nil }
                let rect = view.convert(view.bounds, to: map)
                guard rect.insetBy(dx: -4, dy: -4).contains(location) else { return nil }
                return (annotation, hypot(rect.midX - location.x, rect.midY - location.y))
            }.min(by: { $0.1 < $1.1 })?.0
            if let marker {
                activate(marker, on: map)
                return
            }
            let point = MKMapPoint(map.convert(location, toCoordinateFrom: map))
            for polygon in geometry.reversed() {
                guard polygon.boundingMapRect.contains(point), let code = polygon.isoCode else { continue }
                if polygon.polygons.contains(where: { WorldGeoJSONLoader.contains(point, polygon: $0) }) {
                    onSelect?(code)
                    return
                }
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            var view = touch.view
            while let current = view {
                if current is MKAnnotationView { return false }
                view = current.superview
            }
            return true
        }
    }
}

private final class FriendCountryAnnotation: NSObject, MKAnnotation {
    let code: String
    let coordinate: CLLocationCoordinate2D
    var representative: Profile
    var count: Int
    var tint: UIColor

    init(code: String, coordinate: CLLocationCoordinate2D, representative: Profile, count: Int, tint: UIColor) {
        self.code = code
        self.coordinate = coordinate
        self.representative = representative
        self.count = count
        self.tint = tint
    }

    var title: String? { Locale.current.localizedString(forRegionCode: code) ?? code }
}

private final class FriendCountryAnnotationView: MKAnnotationView {
    private let avatar = UIImageView()
    private let countLabel = UILabel()
    private var imageTask: Task<Void, Never>?
    private var configuredAvatarURL: String?
    private var didConfigureAvatar = false

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        frame = CGRect(x: 0, y: 0, width: 44, height: 44)
        collisionMode = .circle
        clusteringIdentifier = "friend-country"
        displayPriority = .defaultHigh
        canShowCallout = false

        // One country = one compact photo marker. Counts represent people,
        // not locations or live positions.
        avatar.frame = CGRect(x: 3, y: 3, width: 38, height: 38)
        avatar.contentMode = .scaleAspectFill
        avatar.layer.cornerRadius = 19
        avatar.layer.borderWidth = 2
        avatar.layer.borderColor = UIColor.white.cgColor
        avatar.clipsToBounds = true
        avatar.backgroundColor = .systemGray5
        addSubview(avatar)

        countLabel.frame = CGRect(x: 24, y: 27, width: 22, height: 18)
        countLabel.textAlignment = .center
        countLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .bold)
        countLabel.textColor = .white
        countLabel.layer.cornerRadius = 9
        countLabel.layer.borderWidth = 1.5
        countLabel.layer.borderColor = UIColor.white.cgColor
        countLabel.clipsToBounds = true
        addSubview(countLabel)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.2
        layer.shadowRadius = 3
        layer.shadowOffset = CGSize(width: 0, height: 2)
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepareForReuse() {
        super.prepareForReuse()
        imageTask?.cancel()
        imageTask = nil
        configuredAvatarURL = nil
        didConfigureAvatar = false
        avatar.image = UIImage(systemName: "person.crop.circle.fill")
    }

    func configure(_ country: FriendCountryAnnotation) {
        countLabel.backgroundColor = country.tint
        countLabel.isHidden = country.count == 1
        countLabel.text = country.count > 99 ? "99+" : AppNumberFormatting.integerString(country.count)
        accessibilityLabel = country.title
        accessibilityValue = AppNumberFormatting.integerString(country.count)
        let avatarURL = country.representative.avatarUrl
        guard !didConfigureAvatar || configuredAvatarURL != avatarURL else { return }
        didConfigureAvatar = true
        configuredAvatarURL = avatarURL
        imageTask?.cancel()
        avatar.image = UIImage(systemName: "person.crop.circle.fill")
        avatar.tintColor = .systemGray
        guard let url = avatarURL.flatMap(URL.init(string:)) else { return }
        imageTask = Task { @MainActor [weak self] in
            let request = ImageRequest(url: url, processors: [ImageProcessors.Resize(size: CGSize(width: 100, height: 100))])
            guard let image = try? await ImagePipeline.shared.image(for: request), !Task.isCancelled else { return }
            self?.avatar.image = image
        }
    }
}
