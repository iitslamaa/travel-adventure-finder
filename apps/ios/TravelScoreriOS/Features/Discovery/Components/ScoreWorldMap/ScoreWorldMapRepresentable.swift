//
//  ScoreWorldMapRepresentable.swift
//  TravelScoreriOS
//

import SwiftUI
import MapKit

struct ScoreWorldMapRepresentable: UIViewRepresentable {
    
    let countries: [Country]
    let highlightedISOs: [String]
    @Binding var selectedCountryISO: String?
    @Binding var isLoading: Bool
    
    func makeUIView(context: Context) -> MKMapView {
        let mapView = MKMapView()
        mapView.overrideUserInterfaceStyle = .unspecified
        mapView.backgroundColor = .clear
        mapView.isOpaque = false
        
        let config = MKStandardMapConfiguration(elevationStyle: .flat)
        mapView.preferredConfiguration = config
        
        mapView.mapType = .mutedStandard
        mapView.showsBuildings = false
        mapView.pointOfInterestFilter = .excludingAll
        
        mapView.isRotateEnabled = false
        mapView.isPitchEnabled = false
        mapView.showsCompass = false
        mapView.showsScale = false
        
        mapView.delegate = context.coordinator
        
        mapView.setVisibleMapRect(
            MKMapRect.world,
            edgePadding: UIEdgeInsets(top: 20, left: 20, bottom: 20, right: 20),
            animated: false
        )
        
        context.coordinator.mapView = mapView
        loadPolygons(into: mapView, coordinator: context.coordinator)
        
        let tapGesture = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(ScoreWorldMapCoordinator.handleTap(_:))
        )
        mapView.addGestureRecognizer(tapGesture)
        
        return mapView
    }
    
    func updateUIView(_ uiView: MKMapView, context: Context) {
        let normalizedSelection = selectedCountryISO?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        context.coordinator.updateState(selection: normalizedSelection, highlights: highlightedISOs)
        let coordinator = context.coordinator
        guard coordinator.focusState.baseInstalled else { return }
        if coordinator.focusState.installSelection(normalizedSelection, on: uiView) {
            coordinator.rebuildOverlays()
        }
        applyCamera(selection: normalizedSelection, mapView: uiView, coordinator: coordinator)
    }

    private func applyCamera(selection: String?, mapView: MKMapView, coordinator: ScoreWorldMapCoordinator) {
        guard let iso = selection else {
            coordinator.lastZoomedISO = nil
            return
        }
        guard coordinator.lastZoomedISO != iso else { return }
        // Retain intentionally framed legacy/larger countries.
        let overrides: [String: MKCoordinateRegion] = [

            // Bonaire
            "BQ": MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: 12.18, longitude: -68.25),
                span: MKCoordinateSpan(latitudeDelta: 0.6, longitudeDelta: 0.6)
            ),

            // American Samoa
            "AS": MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: -14.27, longitude: -170.70),
                span: MKCoordinateSpan(latitudeDelta: 3.0, longitudeDelta: 3.0)
            ),

            // Anguilla
            "AI": MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: 18.22, longitude: -63.06),
                span: MKCoordinateSpan(latitudeDelta: 0.55, longitudeDelta: 0.75)
            ),

            // Australia (mainland and Tasmania only)
            "AU": MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: -26.0, longitude: 134.0),
                span: MKCoordinateSpan(latitudeDelta: 40.0, longitudeDelta: 48.0)
            ),

            // Canada (mainland-focused to avoid expensive Arctic geometry during pan)
            "CA": MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: 58.0, longitude: -101.0),
                span: MKCoordinateSpan(latitudeDelta: 42.0, longitudeDelta: 78.0)
            ),

            // China (mainland)
            "CN": MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: 35.0, longitude: 103.0),
                span: MKCoordinateSpan(latitudeDelta: 28.0, longitudeDelta: 28.0)
            ),

            // Algeria
            "DZ": MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: 28.0, longitude: 2.6),
                span: MKCoordinateSpan(latitudeDelta: 20.0, longitudeDelta: 20.0)
            ),

            // Fiji
            "FJ": MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: -17.8, longitude: 178.0),
                span: MKCoordinateSpan(latitudeDelta: 8.0, longitudeDelta: 8.0)
            ),

            // United Kingdom (mainland only)
            "GB": MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: 54.5, longitude: -3.0),
                span: MKCoordinateSpan(latitudeDelta: 10.0, longitudeDelta: 10.0)
            ),

            // Kiribati
            "KI": MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: 1.9, longitude: -157.4),
                span: MKCoordinateSpan(latitudeDelta: 30.0, longitudeDelta: 30.0)
            ),

            // New Zealand
            "NZ": MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: -41.0, longitude: 173.0),
                span: MKCoordinateSpan(latitudeDelta: 12.0, longitudeDelta: 12.0)
            ),

            // Russia
            "RU": MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: 60.0, longitude: 100.0),
                span: MKCoordinateSpan(latitudeDelta: 50.0, longitudeDelta: 100.0)
            ),

            // Solomon Islands
            "SB": MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: -9.6, longitude: 160.2),
                span: MKCoordinateSpan(latitudeDelta: 10.0, longitudeDelta: 10.0)
            ),

            // Sierra Leone
            "SL": MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: 8.6, longitude: -11.8),
                span: MKCoordinateSpan(latitudeDelta: 4.0, longitudeDelta: 4.0)
            ),

            // Suriname
            "SR": MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: 4.0, longitude: -56.0),
                span: MKCoordinateSpan(latitudeDelta: 7.0, longitudeDelta: 7.0)
            ),

            // France (mainland only – slightly more zoomed out)
            "FR": MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: 46.5, longitude: 2.5),
                span: MKCoordinateSpan(latitudeDelta: 11.0, longitudeDelta: 11.0)
            ),

            // United States (mainland focus – further zoomed out)
            "US": MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: 39.8, longitude: -98.6),
                span: MKCoordinateSpan(latitudeDelta: 40.0, longitudeDelta: 70.0)
            ),

            // Singapore
            "SG": MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: 1.35, longitude: 103.82),
                span: MKCoordinateSpan(latitudeDelta: 0.3, longitudeDelta: 0.3)
            ),

            // French Southern Territories
            "TF": MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: -49.3, longitude: 69.2),
                span: MKCoordinateSpan(latitudeDelta: 8.0, longitudeDelta: 8.0)
            ),

            // Saint Helena
            "SH": MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: -15.96, longitude: -5.72),
                span: MKCoordinateSpan(latitudeDelta: 2.5, longitudeDelta: 2.5)
            ),
        ]


        // Large-country overview framing is a deliberate design choice.
        // Small countries with detailed land geometry use fitted bounds.
        let legacyFraming: Set<String> = ["AU", "CA", "CN", "DZ", "GB", "NZ", "RU", "FR", "US"]
        if let override = overrides[iso], legacyFraming.contains(iso) {
            mapView.setRegion(override, animated: true)
        } else if WorldGeoJSONLoader.detailBoundary(for: iso) != nil,
                  coordinator.focusState.zoom(to: iso, on: mapView) {
            // Fitted from the detail map's actual land geometry.
        } else if let override = overrides[iso] {
            mapView.setRegion(override, animated: true)
        } else {
            coordinator.zoomToCountry(iso: iso)
        }
        coordinator.lastZoomedISO = iso
    }

    static func dismantleUIView(_ uiView: MKMapView, coordinator: ScoreWorldMapCoordinator) {
        coordinator.mapView = nil
        coordinator.onSelectionChange = nil
        uiView.delegate = nil
        uiView.removeOverlays(uiView.overlays)
        uiView.gestureRecognizers?.forEach { uiView.removeGestureRecognizer($0) }
    }
    
    func makeCoordinator() -> ScoreWorldMapCoordinator {
        let coordinator = ScoreWorldMapCoordinator(
            countries: countries,
            highlightedISOs: highlightedISOs
        )

        coordinator.onSelectionChange = { newValue in
            DispatchQueue.main.async {
                self.selectedCountryISO = newValue
            }
        }

        return coordinator
    }
}

// MARK: - Private Helpers

private extension ScoreWorldMapRepresentable {
    func loadPolygons(into mapView: MKMapView, coordinator: ScoreWorldMapCoordinator) {
        DispatchQueue.global(qos: .userInitiated).async {
            let polygons = WorldGeoJSONLoader.loadPolygons()
            // Warm the compact detail cache off the main thread.
            _ = WorldGeoJSONLoader.detailBoundary(for: "BB")
            DispatchQueue.main.async {
                guard coordinator.mapView === mapView, mapView.delegate != nil else { return }
                mapView.addOverlays(polygons)
                coordinator.focusState.baseInstalled = true
                // Selection can arrive while the initial world data loads.
                let iso = coordinator.selectedCountryISO
                if coordinator.focusState.installSelection(iso, on: mapView) {
                    coordinator.rebuildOverlays()
                }
                applyCamera(selection: iso, mapView: mapView, coordinator: coordinator)
                isLoading = false
            }
        }
    }
}


// Applies only the selected country's detail geometry. Crucially, each map
// (including the two independent profile sections) owns its own state.
final class CountryWorldMapFocusState {
    var baseInstalled = false
    private(set) var selectedISO: String?
    private(set) var closeFocus = false
    private(set) var reliableBoundary = true

    @discardableResult
    func installSelection(_ iso: String?, on mapView: MKMapView) -> Bool {
        guard baseInstalled, selectedISO != iso else { return false }
        let old = selectedISO
        selectedISO = iso
        reliableBoundary = iso.map { WorldGeoJSONLoader.hasReliableCloseUpBoundary(for: $0) } ?? true
        closeFocus = false

        let toReplace = mapView.overlays.compactMap { $0 as? CountryPolygon }.filter {
            $0.isoCode == old || $0.isoCode == iso
        }
        mapView.removeOverlays(toReplace)
        if let old {
            mapView.addOverlays(WorldGeoJSONLoader.loadPolygons().filter { $0.isoCode == old })
        }
        if let iso {
            let focused = WorldGeoJSONLoader.focusedPolygons(for: iso)
            mapView.addOverlays(focused)
            if let rect = CountryMapRegionResolver.fittedRect(for: iso, overlays: focused),
               max(rect.width, rect.height) / MKMapRect.world.width * 360 < 2.5 {
                closeFocus = true
            }
        }
        return true
    }

    func zoom(to iso: String, on mapView: MKMapView) -> Bool {
        if let override = CountryMapRegionResolver.regionOverride(for: iso) {
            mapView.setRegion(override, animated: true)
            return true
        }
        // Use the exact same focus rect as the detail card.
        let polygons = mapView.overlays.compactMap { $0 as? CountryPolygon }.filter { $0.isoCode == iso }
        guard let rect = CountryMapRegionResolver.fittedRect(for: iso, overlays: polygons) else { return false }
        mapView.setVisibleMapRect(rect, edgePadding: UIEdgeInsets(top: 28, left: 28, bottom: 28, right: 28), animated: true)
        return true
    }

    func updateZoom(on mapView: MKMapView) -> Bool {
        let next = mapView.region.span.longitudeDelta < 3.5
        guard next != closeFocus else { return false }
        closeFocus = next
        return true
    }

    func shouldHide(_ polygon: CountryPolygon) -> Bool {
        // Do not paint neighboring generalized land polygons over a
        // close-up coast or extend a low-resolution island into the ocean.
        guard closeFocus else { return false }
        return polygon.isoCode != selectedISO || !reliableBoundary
    }
}
