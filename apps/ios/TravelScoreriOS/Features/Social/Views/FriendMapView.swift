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
    let byLayer: [FriendMapLayer: [String: [Profile]]]

    func people(in code: String, layer: FriendMapLayer) -> [Profile] {
        byLayer[layer]?[code] ?? []
    }
}

@MainActor
private final class FriendMapModel: ObservableObject {
    @Published private(set) var snapshot: FriendMapSnapshot?
    @Published private(set) var countries: [String: Country] = [:]
    @Published private(set) var isLoading = false
    @Published private(set) var failed = false

    private let friendService = FriendService()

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
            let friends = try await friendService.fetchFriends(for: userID, forceRefresh: true)
            let ids = friends.map(\.id)
            try Task.checkCancellation()
            guard SupabaseManager.shared.currentUserId == userID else { return }
            if let snapshot, snapshot.friendIDs != Set(ids) {
                // Do not keep stale information from a removed friend if a
                // subsequent membership request fails.
                self.snapshot = nil
            }
            async let visited = fetchMembership(in: "user_traveled", ids: ids)
            async let bucket = fetchMembership(in: "user_bucket_list", ids: ids)
            let (visitedRows, bucketRows) = try await (visited, bucket)
            try Task.checkCancellation()
            guard SupabaseManager.shared.currentUserId == userID else { return }

            let profiles = Dictionary(friends.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let homes = friends.flatMap { profile in
                profile.homeCountryCodes.map { FriendMapMembership(userID: profile.id, countryID: $0) }
            }
            snapshot = FriendMapSnapshot(friendIDs: Set(profiles.keys), byLayer: [
                .visited: Self.group(visitedRows, profiles: profiles),
                .bucket: Self.group(bucketRows, profiles: profiles),
                .home: Self.group(homes, profiles: profiles)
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

    private static func group(_ rows: [FriendMapMembership], profiles: [UUID: Profile]) -> [String: [Profile]] {
        var idsByCountry: [String: Set<UUID>] = [:]
        for row in rows {
            let code = row.countryID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard code.count == 2, code.allSatisfy(\.isLetter), profiles[row.userID] != nil else { continue }
            idsByCountry[code, default: []].insert(row.userID)
        }
        return idsByCountry.mapValues { ids in
            ids.compactMap { profiles[$0] }.sorted {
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
    @State private var mapLoaded = false
    @State private var selected: CountrySelection?
    @State private var pendingRoute: SocialRoute?

    private struct CountrySelection: Identifiable {
        let id: String
    }

    private var activePeople: [String: [Profile]] {
        // Keep geography in the same catalog as Discover. Restricted locations
        // which have no main catalog entry are not added to the social map.
        (model.snapshot?.byLayer[layer] ?? [:]).filter {
            model.countries.isEmpty || model.countries[$0.key] != nil
        }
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
                        selected = CountrySelection(id: code)
                    }
                )
                if !mapLoaded || (model.isLoading && model.snapshot == nil) {
                    ProgressView()
                        .padding(14)
                        .background(Theme.controlPaper, in: Capsule())
                        .padding(12)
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
                } else if let snapshot = model.snapshot, activePeople.isEmpty {
                    Text(snapshot.friendCount == 0
                         ? String(localized: "country_detail.friends.unlock_signals")
                         : String(localized: "country_detail.friends.nobody_yet"))
                        .font(.subheadline.weight(.medium))
                        .multilineTextAlignment(.center)
                        .padding(12)
                        .background(Theme.controlPaper, in: RoundedRectangle(cornerRadius: 14))
                        .padding(12)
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
                selectedLayer: layer,
                onOpen: { route in
                    pendingRoute = route
                    selected = nil
                }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }

    private var layerPicker: some View {
        HStack(spacing: 4) {
            ForEach(FriendMapLayer.allCases) { option in
                Button {
                    layer = option
                } label: {
                    Text(option.title)
                        .font(.subheadline.weight(layer == option ? .semibold : .medium))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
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
    @State var selectedLayer: FriendMapLayer
    let onOpen: (SocialRoute) -> Void
    @Environment(\.dismiss) private var dismiss

    private var name: String {
        country?.localizedDisplayName ?? Locale.current.localizedString(forRegionCode: code) ?? code
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .background(.white.opacity(0.8), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("common.done"))
                Text(code.flagEmoji)
                    .font(.title2)
                    .accessibilityHidden(true)

                if let country {
                    Button { onOpen(.country(country)) } label: {
                        HStack(spacing: 6) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(name).font(.headline)
                                if let region = country.localizedRegionLabel {
                                    Text(region).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 4)
                            if let score = country.score { ScorePill(score: score, compact: true) }
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else {
                    Text(name).font(.headline).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 8)

            HStack(spacing: 6) {
                ForEach(FriendMapLayer.allCases) { option in
                    Button {
                        selectedLayer = option
                    } label: {
                        VStack(spacing: 4) {
                            Text(AppNumberFormatting.integerString(snapshot?.people(in: code, layer: option).count ?? 0))
                                .font(.headline.monospacedDigit())
                            Text(option.title)
                                .font(.caption.weight(.semibold))
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .foregroundStyle(option == selectedLayer ? .white : Color(uiColor: option.tint))
                        .frame(maxWidth: .infinity, minHeight: 54)
                        .padding(.vertical, 4)
                        .background {
                            RoundedRectangle(cornerRadius: 13)
                                .fill(option == selectedLayer ? Color(uiColor: option.tint) : Color(uiColor: option.tint).opacity(0.08))
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(option == selectedLayer ? .isSelected : [])
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            List {
                let people = snapshot?.people(in: code, layer: selectedLayer) ?? []
                if people.isEmpty {
                    Text("country_detail.friends.nobody_yet")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .listRowBackground(Theme.controlPaper)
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
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
        }
        .background(Theme.controlPaper.ignoresSafeArea())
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
            let overview = WorldGeoJSONLoader.loadPolygons()
            // The global map needs only the lightweight overview. The
            // high-resolution boundaries are reserved for the detail card.
            DispatchQueue.main.async {
                guard coordinator.map === map, map.delegate != nil else { return }
                coordinator.install(overview, on: map)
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
        private var displayedMarkers: [MKAnnotation] = []
        private var markerKeys: Set<String>?
        private weak var lastActivatedMarker: NSObject?
        private var lastMarkerActivation: TimeInterval = 0
        private var layer: FriendMapLayer = .visited
        private var people: [String: [Profile]] = [:]
        private var signature: [String: [String]] = [:]

        func install(_ polygons: [CountryPolygon], on map: MKMapView) {
            geometry = polygons
            let grouped = Dictionary(grouping: polygons, by: { $0.isoCode ?? "" })
            for (code, group) in grouped where !code.isEmpty {
                let shapes = group.flatMap(\.polygons)
                guard let largest = shapes.max(by: { $0.boundingMapRect.width * $0.boundingMapRect.height < $1.boundingMapRect.width * $1.boundingMapRect.height }) else { continue }
                let rect = largest.boundingMapRect
                coordinates[code] = MKMapPoint(x: rect.midX, y: rect.midY).coordinate
            }
            // Do not add hundreds of invisible or detailed polygons to
            // VectorKit. A single lightweight overlay per highlighted
            // country is sufficient; markers represent very small islands.
            rebuildOverlays(on: map)
            rebuildMarkers(on: map)
            map.setRegion(MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: 13, longitude: 0),
                span: MKCoordinateSpan(latitudeDelta: 146, longitudeDelta: 360)
            ), animated: false)
        }

        func update(layer: FriendMapLayer, people: [String: [Profile]], on map: MKMapView) {
            let next = people.mapValues { $0.map { "\($0.id):\($0.avatarUrl ?? "")" } }
            guard next != signature || self.layer != layer else { return }
            let colorsChanged = Set(next.keys) != Set(signature.keys) || self.layer != layer
            signature = next
            markerKeys = nil
            self.layer = layer
            self.people = people
            if colorsChanged { rebuildOverlays(on: map) }
            rebuildMarkers(on: map)
        }

        private func rebuildOverlays(on map: MKMapView) {
            map.removeOverlays(map.overlays)
            let visible = geometry.filter { polygon in
                guard let code = polygon.isoCode, people[code]?.isEmpty == false else { return false }
                let rect = polygon.boundingMapRect
                // Tiny low-resolution shapes can look like triangles at close
                // zoom. Leave the actual coastline visible and use its marker.
                return max(rect.width, rect.height) >= MKMapRect.world.width * 0.005
            }
            map.addOverlays(visible, level: .aboveRoads)
        }

        private func rebuildMarkers(on map: MKMapView) {
            guard !geometry.isEmpty, map.bounds.width > 0, map.bounds.height > 0 else { return }
            // Cluster by actual screen distance, not geographic degrees.
            // Anchor clusters at the first country so centers remain stable,
            // and ensure neighboring 44pt markers never overlap.
            let bounds = map.bounds.insetBy(dx: -40, dy: -40)
            var groups: [[FriendCountryAnnotation]] = []
            var centers: [CGPoint] = []
            for code in people.keys.sorted() {
                guard let profiles = people[code], let first = profiles.first,
                      let coordinate = coordinates[code] else { continue }
                let pixel = map.convert(coordinate, toPointTo: map)
                guard bounds.contains(pixel) else { continue }
                let marker = FriendCountryAnnotation(code: code, coordinate: coordinate, representative: first, count: profiles.count, tint: layer.tint)
                if let index = centers.firstIndex(where: { hypot($0.x - pixel.x, $0.y - pixel.y) < 60 }) {
                    groups[index].append(marker)
                } else {
                    centers.append(pixel)
                    groups.append([marker])
                }
            }
            let nextKeys = Set(groups.map { $0.map(\.code).joined(separator: ",") })
            guard nextKeys != markerKeys else { return }
            markerKeys = nextKeys
            map.removeAnnotations(displayedMarkers)
            displayedMarkers = groups.compactMap { group -> MKAnnotation? in
                if group.count == 1 { return group.first }
                return FriendRegionAnnotation(members: group, tint: layer.tint)
            }
            map.addAnnotations(displayedMarkers)
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            rebuildMarkers(on: mapView)
        }

        private func style(_ renderer: MKMultiPolygonRenderer, polygon: CountryPolygon) {
            let highlighted = polygon.isoCode.flatMap { people[$0] }?.isEmpty == false
            renderer.fillColor = highlighted ? layer.tint.withAlphaComponent(0.34) : UIColor.clear
            renderer.strokeColor = highlighted ? layer.tint.withAlphaComponent(0.8) : UIColor.clear
            renderer.lineWidth = highlighted ? 1 : 0
            renderer.lineJoin = .round
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            guard let polygon = overlay as? CountryPolygon else { return MKOverlayRenderer(overlay: overlay) }
            let renderer = MKMultiPolygonRenderer(multiPolygon: polygon)
            style(renderer, polygon: polygon)
            return renderer
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if let country = annotation as? FriendCountryAnnotation {
                guard let view = mapView.dequeueReusableAnnotationView(withIdentifier: "friend-country", for: country) as? FriendCountryAnnotationView else { return nil }
                view.configure(country)
                return view
            }
            if let cluster = annotation as? FriendRegionAnnotation {
                guard let view = mapView.dequeueReusableAnnotationView(withIdentifier: "friend-cluster", for: cluster) as? MKMarkerAnnotationView else { return nil }
                view.clusteringIdentifier = nil
                view.markerTintColor = cluster.tint
                view.glyphText = AppNumberFormatting.integerString(cluster.members.count)
                view.titleVisibility = .hidden
                view.subtitleVisibility = .hidden
                view.displayPriority = .required
                view.canShowCallout = false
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
            } else if let cluster = annotation as? FriendRegionAnnotation {
                let points = cluster.members.map { MKMapPoint($0.coordinate) }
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
            let marker = displayedMarkers.compactMap { annotation -> (MKAnnotation, CGFloat)? in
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
                if polygon.polygons.contains(where: { contains(point, polygon: $0) }) {
                    onSelect?(code)
                    return
                }
            }
        }

        // Hit-test the cached map-space geometry directly; do not create
        // renderers for non-highlighted countries just to make them tappable.
        private func contains(_ point: MKMapPoint, polygon: MKPolygon) -> Bool {
            guard polygon.boundingMapRect.contains(point), polygon.pointCount >= 3 else { return false }
            let points = polygon.points()
            var inside = false
            var previous = polygon.pointCount - 1
            for index in 0..<polygon.pointCount {
                let first = points[index], last = points[previous]
                if (first.y > point.y) != (last.y > point.y),
                   point.x < (last.x - first.x) * (point.y - first.y) / (last.y - first.y) + first.x {
                    inside.toggle()
                }
                previous = index
            }
            return inside && !(polygon.interiorPolygons ?? []).contains { contains(point, polygon: $0) }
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
    let representative: Profile
    let count: Int
    let tint: UIColor

    init(code: String, coordinate: CLLocationCoordinate2D, representative: Profile, count: Int, tint: UIColor) {
        self.code = code
        self.coordinate = coordinate
        self.representative = representative
        self.count = count
        self.tint = tint
    }

    var title: String? { Locale.current.localizedString(forRegionCode: code) ?? code }
}

private final class FriendRegionAnnotation: NSObject, MKAnnotation {
    let members: [FriendCountryAnnotation]
    let tint: UIColor
    let coordinate: CLLocationCoordinate2D

    init(members: [FriendCountryAnnotation], tint: UIColor) {
        self.members = members
        self.tint = tint
        self.coordinate = members.first?.coordinate ?? CLLocationCoordinate2D(latitude: 0, longitude: 0)
    }

    var title: String? { members.compactMap(\.title).prefix(3).joined(separator: ", ") }
}

private final class FriendCountryAnnotationView: MKAnnotationView {
    private let avatar = UIImageView()
    private let countLabel = UILabel()
    private var imageTask: Task<Void, Never>?

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        frame = CGRect(x: 0, y: 0, width: 44, height: 44)
        collisionMode = .circle
        clusteringIdentifier = nil
        displayPriority = .required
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
        avatar.image = UIImage(systemName: "person.crop.circle.fill")
    }

    func configure(_ country: FriendCountryAnnotation) {
        imageTask?.cancel()
        avatar.image = UIImage(systemName: "person.crop.circle.fill")
        avatar.tintColor = .systemGray
        countLabel.backgroundColor = country.tint
        countLabel.isHidden = country.count == 1
        countLabel.text = country.count > 99 ? "99+" : AppNumberFormatting.integerString(country.count)
        accessibilityLabel = country.title
        accessibilityValue = AppNumberFormatting.integerString(country.count)
        guard let url = country.representative.avatarUrl.flatMap(URL.init(string:)) else { return }
        imageTask = Task { @MainActor [weak self] in
            let request = ImageRequest(url: url, processors: [ImageProcessors.Resize(size: CGSize(width: 100, height: 100))])
            guard let image = try? await ImagePipeline.shared.image(for: request), !Task.isCancelled else { return }
            self?.avatar.image = image
        }
    }
}
