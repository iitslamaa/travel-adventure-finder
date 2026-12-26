//
//  WorldGeoJSONLoader.swift
//


import Foundation
import MapKit

class CountryPolygon: MKMultiPolygon {
    var isoCode: String?
    var countryName: String?
    var isFocusedDetail = false
}

/// Keep land overlays independent of MapKit's polygon level-of-detail
/// simplification and cached tile fills. Reuse one immutable renderer-space
/// path for each overlay at all zooms, preserving interior holes and islands.
final class CountryLandOverlayRenderer: MKOverlayPathRenderer {
    override func createPath() {
        let polygons: [MKPolygon]
        if let polygon = overlay as? MKPolygon {
            polygons = [polygon]
        } else if let multi = overlay as? MKMultiPolygon {
            polygons = multi.polygons
        } else {
            path = CGMutablePath()
            return
        }
        let outline = CGMutablePath()
        func addRing(_ ring: MKPolygon) {
            guard ring.pointCount >= 3 else { return }
            let points = ring.points()
            outline.move(to: point(for: points[0]))
            for index in 1..<ring.pointCount {
                outline.addLine(to: point(for: points[index]))
            }
            outline.closeSubpath()
        }
        for polygon in polygons {
            addRing(polygon)
            for hole in polygon.interiorPolygons ?? [] { addRing(hole) }
        }
        path = outline.copy()
    }

    override func fillPath(_ path: CGPath, in context: CGContext) {
        // The even-odd rule preserves interior holes regardless of source
        // ring orientation. All landmasses remain independent subpaths.
        context.addPath(path)
        context.drawPath(using: .eoFill)
    }

    // MapKit's inherited path renderer can cache an incomplete tile at a
    // world/region boundary. Draw the same immutable path in every requested
    // tile, using the tile's context transform and clip supplied by MapKit.
    // This avoids its internal path simplification and tile culling.
    override func canDraw(_ mapRect: MKMapRect, zoomScale: MKZoomScale) -> Bool {
        path != nil && !path.isEmpty
    }

    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard let path, !path.isEmpty, zoomScale > 0 else { return }
        context.saveGState()
        if let fillColor, fillColor.cgColor.alpha > 0 {
            context.setFillColor(fillColor.cgColor)
            fillPath(path, in: context)
        }
        if let strokeColor, strokeColor.cgColor.alpha > 0, lineWidth > 0 {
            context.setStrokeColor(strokeColor.cgColor)
            context.setLineWidth(lineWidth / zoomScale)
            context.setLineJoin(lineJoin)
            context.setLineCap(lineCap)
            context.addPath(path)
            context.strokePath()
        }
        context.restoreGState()
    }

}

struct WorldGeoJSONLoader {

    // Country cards need more coastline detail than the world overview.
    // This separately bundled, bounded dataset is decoded once, not fetched
    // or regenerated when opening a country. The existing world map caches
    // and selection behavior remain unchanged.
    struct DetailBoundary {
        let polygons: [MKPolygon]
        let source: String
        let previewRect: MKMapRect?

        var usesGeoBoundaries: Bool { source == "geoBoundaries" }
        var attribution: String? { source == "Natural Earth" ? nil : source }

    }

    private struct DetailProperties: Decodable {
        let ISO_A2: String
        let source: String
        let preview_focus: [Double]?
    }

    private static let cachedDetailBoundaries: [String: DetailBoundary] = {
        // Keep the independently licensed overrides separate on disk.
        // Decode in priority order so a missing or invalid supplemental
        // resource safely retains the previously bundled country geometry.
        let resources = ["country_detail_boundaries",
                         "country_detail_boundaries_extra",
                         "country_detail_boundaries_odbl"]
        let objects: [MKGeoJSONObject] = resources.flatMap { name -> [MKGeoJSONObject] in
            guard let url = Bundle.main.url(forResource: name, withExtension: "geo.json"),
                  let data = try? Data(contentsOf: url),
                  let decoded = try? MKGeoJSONDecoder().decode(data) else { return [] }
            return decoded
        }

        var boundaries: [String: DetailBoundary] = [:]
        for case let feature as MKGeoJSONFeature in objects {
            guard let data = feature.properties,
                  let properties = try? JSONDecoder().decode(DetailProperties.self, from: data),
                  let iso = normalizeIso(properties.ISO_A2) else { continue }

            let polygons: [MKPolygon] = feature.geometry.flatMap { geometry in
                if let polygon = geometry as? MKPolygon {
                    return [polygon]
                }
                if let multiPolygon = geometry as? MKMultiPolygon {
                    return multiPolygon.polygons
                }
                return []
            }
            // Keep interior rings intact and use the old map if the detail
            // resource is absent, corrupt, or cannot supply this country.
            guard !polygons.isEmpty,
                  polygons.allSatisfy({ $0.pointCount >= 3 && !$0.boundingMapRect.isNull && !$0.boundingMapRect.isEmpty })
            else { continue }

            var previewRect: MKMapRect?
            if let bounds = properties.preview_focus, bounds.count == 4,
               bounds.allSatisfy({ $0.isFinite }), bounds[0] < bounds[2], bounds[1] < bounds[3] {
                let topLeft = MKMapPoint(CLLocationCoordinate2D(latitude: bounds[3], longitude: bounds[0]))
                let bottomRight = MKMapPoint(CLLocationCoordinate2D(latitude: bounds[1], longitude: bounds[2]))
                previewRect = MKMapRect(x: topLeft.x, y: topLeft.y,
                                        width: bottomRight.x - topLeft.x, height: bottomRight.y - topLeft.y)
            }

            boundaries[iso] = DetailBoundary(polygons: polygons, source: properties.source, previewRect: previewRect)
        }
        return boundaries
    }()

    static func detailBoundary(for iso: String) -> DetailBoundary? {
        guard let normalized = normalizeIso(iso) else { return nil }
        return cachedDetailBoundaries[normalized]
    }

    /// The same vetted coastline used by country cards is used in every
    /// selected world map. Leave the inexpensive global overview intact.
    static func focusedPolygons(for iso: String) -> [CountryPolygon] {
        guard let normalized = normalizeIso(iso) else { return [] }
        let overview = cachedSimplifiedPolygons.filter { $0.isoCode == normalized }
        guard let detail = detailBoundary(for: normalized) else { return overview }
        // Keep each landmass independent so a very small island is not
        // flattened by a world-wide multi-polygon renderer.
        return detail.polygons.map { polygon in
            let focus = CountryPolygon([polygon])
            focus.isoCode = normalized
            focus.countryName = overview.first?.countryName
            focus.isFocusedDetail = true
            return focus
        }
    }

    /// Social maps are zoomable: reuse the already-vetted, bounded detail
    /// resource wherever available rather than magnifying the coarse overview.
    /// Keep the overview fallback for countries without a vetted substitute.
    /// Spatially distant islands get separate overlays so MapKit doesn't
    /// rasterize a tiny island into a country-wide bounding rectangle.
    private static let cachedSocialGeometry: [CountryPolygon] = {
        cachedSimplifiedPolygons.flatMap { overview -> [CountryPolygon] in
            guard let iso = overview.isoCode, let detail = detailBoundary(for: iso) else { return [overview] }
            let shapes = detail.polygons
            // A single grouped overlay is economical for coherent landmasses.
            // Use regional groups for large, dispersed archipelagos.
            let groups: [[MKPolygon]]
            if shapes.count <= 1 || (detail.previewRect == nil && overview.boundingMapRect.width < MKMapRect.world.width / 12
                                    && overview.boundingMapRect.height < MKMapRect.world.height / 12) {
                groups = [shapes]
            } else {
                let tileSize = MKMapRect.world.width / 24
                let tiles = Dictionary(grouping: shapes) { polygon in
                    let rect = polygon.boundingMapRect
                    return "\(Int(rect.midX / tileSize)):\(Int(rect.midY / tileSize))"
                }
                groups = tiles.keys.sorted().compactMap { tiles[$0] }
            }
            return groups.map { group in
                let polygon = CountryPolygon(group)
                polygon.isoCode = iso
                polygon.countryName = overview.countryName
                polygon.isFocusedDetail = true
                return polygon
            }
        }.sorted { ($0.isoCode ?? "") < ($1.isoCode ?? "") }
    }()

    static func socialMapGeometry() -> [CountryPolygon] { cachedSocialGeometry }

    private static let cachedSocialAnchors = socialMapAnchors(for: cachedSocialGeometry)
    static func cachedSocialMapAnchors() -> [String: CLLocationCoordinate2D] { cachedSocialAnchors }

    /// Use the true main-landmass area, not its bounding-box area, and find
    /// an interior point in projected map space. A bounding-box midpoint
    /// can land in the ocean or another country (Norway, Vietnam, etc.).
    static func socialMapAnchors(for geometry: [CountryPolygon]) -> [String: CLLocationCoordinate2D] {
        let grouped = Dictionary(grouping: geometry, by: { $0.isoCode ?? "" })
        return grouped.compactMapValues { group in
            let shapes = group.flatMap(\.polygons)
            guard let main = shapes.max(by: { polygonArea($0) < polygonArea($1) }),
                  let anchor = interiorAnchor(main) else { return nil }
            return anchor.coordinate
        }
    }

    private static func polygonArea(_ polygon: MKPolygon) -> Double {
        guard polygon.pointCount >= 3 else { return 0 }
        let points = polygon.points()
        // Translate coordinates to avoid catastrophic cancellation on tiny islands.
        let origin = points[0]
        var area = 0.0
        var previous = polygon.pointCount - 1
        for i in 0..<polygon.pointCount {
            let a = points[previous], b = points[i]
            area += (a.x - origin.x) * (b.y - origin.y) - (b.x - origin.x) * (a.y - origin.y)
            previous = i
        }
        return abs(area) / 2 - (polygon.interiorPolygons ?? []).reduce(0) { $0 + polygonArea($1) }
    }

    static func contains(_ point: MKMapPoint, polygon: MKPolygon) -> Bool {
        guard polygon.pointCount >= 3, polygon.boundingMapRect.contains(point) else { return false }
        let points = polygon.points()
        var inside = false
        var previous = polygon.pointCount - 1
        for i in 0..<polygon.pointCount {
            let first = points[i], last = points[previous]
            if (first.y > point.y) != (last.y > point.y),
               point.x < (last.x - first.x) * (point.y - first.y) / (last.y - first.y) + first.x {
                inside.toggle()
            }
            previous = i
        }
        return inside && !(polygon.interiorPolygons ?? []).contains { contains(point, polygon: $0) }
    }

    private static func interiorAnchor(_ polygon: MKPolygon) -> MKMapPoint? {
        let rect = polygon.boundingMapRect
        guard polygon.pointCount >= 3, rect.width > 0, rect.height > 0 else { return nil }
        let rings = [polygon] + (polygon.interiorPolygons ?? [])
        // Sample horizontal sections, including the central latitude. The
        // even-odd intersections exclude water/holes; prefer broad interior
        // spans near the center instead of a concavity or detached island.
        var best: MKMapPoint?
        var bestScore = -Double.infinity
        for row in 0..<33 {
            let y = rect.minY + rect.height * (Double(row) + 0.5) / 33
            var crossings: [Double] = []
            for ring in rings {
                let points = ring.points()
                guard ring.pointCount >= 3 else { continue }
                var previous = ring.pointCount - 1
                for i in 0..<ring.pointCount {
                    let a = points[previous], b = points[i]
                    if (a.y > y) != (b.y > y) {
                        crossings.append(a.x + (b.x - a.x) * (y - a.y) / (b.y - a.y))
                    }
                    previous = i
                }
            }
            crossings.sort()
            for i in stride(from: 0, to: crossings.count - crossings.count % 2, by: 2) {
                let left = crossings[i], right = crossings[i + 1]
                guard right > left else { continue }
                let point = MKMapPoint(x: (left + right) / 2, y: y)
                let distance = abs(y - rect.midY) / rect.height + abs(point.x - rect.midX) / rect.width
                let score = (right - left) / (1 + 4 * distance)
                if score > bestScore && contains(point, polygon: polygon) {
                    best = point
                    bestScore = score
                }
            }
        }
        return best
    }

    /// A generalized coastline can appear reasonably accurate at world scale
    /// yet be visibly misleading at island scale. If no vetted detailed
    /// source exists, don't paint a close-up triangle over Apple Maps.
    static func hasReliableCloseUpBoundary(for iso: String) -> Bool {
        if let boundary = detailBoundary(for: iso), boundary.attribution != nil { return true }
        let polygons = detailBoundary(for: iso)?.polygons
            ?? cachedSimplifiedPolygons.filter { $0.isoCode == iso.uppercased() }.flatMap(\.polygons)
        guard let largest = polygons.max(by: {
            $0.boundingMapRect.width * $0.boundingMapRect.height < $1.boundingMapRect.width * $1.boundingMapRect.height
        }) else { return false }
        let extent = polygons.dropFirst().reduce(polygons[0].boundingMapRect) { $0.union($1.boundingMapRect) }
        // A dispersed archipelago's overview is not a close-up of one tiny island.
        if max(extent.width, extent.height) / MKMapRect.world.width * 360 >= 1.5 { return true }
        let rect = largest.boundingMapRect
        let span = max(rect.width, rect.height) / MKMapRect.world.width * 360
        if span < 1.5 && largest.pointCount < 60 { return false }
        if span < 1.5 && largest.pointCount < 120 {
            let points = largest.points()
            let longest = (0..<largest.pointCount).map { index in
                let first = points[index]
                let second = points[(index + 1) % largest.pointCount]
                return hypot(second.x - first.x, second.y - first.y)
            }.max() ?? 0
            if longest > max(rect.width, rect.height) * 0.25 { return false }
        }
        return true
    }

    private static let cachedSimplifiedPolygons = decodePolygons(fileName: "travelaf.world.simplified")
    private static let cachedFullPolygons = decodePolygons(fileName: "travelaf.world.full")

    // RN parity: ISO3 -> ISO2 map (optional file: iso3_to_iso2.json)
    private static var iso3ToIso2: [String: String] = {
        guard
            let url = Bundle.main.url(forResource: "iso3_to_iso2", withExtension: "json"),
            let data = try? Data(contentsOf: url),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: String]
        else {
            return [:]
        }
        return json.reduce(into: [String: String]()) { result, pair in
            result[pair.key.uppercased()] = pair.value.uppercased()
        }
    }()

    private static func normalizeIso(_ value: String?) -> String? {
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
              raw != "-99"
        else { return nil }

        if raw == "UK" { return "GB" }
        if raw.count == 2, raw.unicodeScalars.allSatisfy({ (65...90).contains(Int($0.value)) }) { return raw }
        return nil
    }

    static func loadPolygons(selectedIso: String? = nil) -> [CountryPolygon] {
        selectedIso == nil ? cachedSimplifiedPolygons : cachedFullPolygons
    }

    private static func decodePolygons(fileName: String) -> [CountryPolygon] {

        guard let url = Bundle.main.url(forResource: fileName, withExtension: "geo.json"),
              let data = try? Data(contentsOf: url) else {
            return []
        }

        let decoder = MKGeoJSONDecoder()
        guard let geoObjects = try? decoder.decode(data) else {
            return []
        }

        var countryPolygonsByISO: [String: [MKPolygon]] = [:]
        var countryNamesByISO: [String: String] = [:]

        for object in geoObjects {
            guard let feature = object as? MKGeoJSONFeature else { continue }

            var iso: String?
            var name: String?

            if let propertiesData = feature.properties,
               let jsonObject = try? JSONSerialization.jsonObject(with: propertiesData) as? [String: Any] {

                name =
                    (jsonObject["name"] as? String)
                    ?? (jsonObject["ADMIN"] as? String)
                    ?? (jsonObject["NAME"] as? String)

                // Force all Cyprus-related geometries (including Northern Cyprus and UN buffer zone)
                // to map to Republic of Cyprus ISO code
                if let upperName = name?.uppercased() {
                    if upperName.contains("CYPRUS") ||
                       upperName.contains("NORTHERN CYPRUS") ||
                       upperName.contains("BUFFER ZONE") {
                        iso = "CY"
                    }
                }

                // RN-style layered ISO resolution
                let nameOverrides: [String: String] = [
                    "SOMALILAND": "SO",
                    "SOMALIA": "SO",
                    "TAIWAN": "TW",
                    "FRENCH GUIANA": "GF",
                    "MARTINIQUE": "MQ",
                    "GUADELOUPE": "GP",
                    "RÉUNION": "RE",
                    "REUNION": "RE",
                    "MAYOTTE": "YT"
                ]

                let featureName = name?.uppercased()
                let adminCode = jsonObject["ADM0_A3"] as? String
                // Natural Earth uses USA/US as its fallback ISO for the
                // individually named Minor Outlying Islands. Their ADM0
                // code UMI identifies the separate UM catalog territory.
                if adminCode == "UMI" {
                    iso = "UM"
                    name = "United States Minor Outlying Islands"
                }
                let isoA2 = jsonObject["ISO_A2"] as? String
                let isoA2EH = jsonObject["ISO_A2_EH"] as? String
                // These non-ISO geographic postal aliases otherwise put
                // Korean DMZ polygons in Algeria, Siachen in Singapore,
                // Serranilla in Solomon Islands, Scarborough in Suriname,
                // or Guantanamo Bay in the United Kingdom. Keep such
                // features unassigned rather than inventing sovereignty.
                let ambiguousPostalAdmins: Set<String> = ["KNX", "KNZ", "KAS", "SER", "SCR", "USG"]
                let geounitCode = jsonObject["GU_A3"] as? String ?? ""
                let postal = ambiguousPostalAdmins.contains(geounitCode) ? nil : jsonObject["POSTAL"] as? String
                let isoA3EH = jsonObject["ISO_A3_EH"] as? String
                let isoA3 = jsonObject["ISO_A3"] as? String
                let shapeGroup = jsonObject["shapeGroup"] as? String

                let rawIso =
                    nameOverrides[featureName ?? ""]
                    ?? normalizeIso(isoA2)
                    ?? normalizeIso(isoA2EH)
                    ?? (postal?.count == 2 ? normalizeIso(postal) : nil)
                    ?? (isoA3EH?.count == 3 ? normalizeIso(String(isoA3EH!.prefix(2))) : nil)
                    ?? (isoA3?.count == 3 ? normalizeIso(String(isoA3!.prefix(2))) : nil)
                    ?? (shapeGroup != nil ? iso3ToIso2[shapeGroup!.uppercased()] : nil)

                if iso == nil {
                    iso = normalizeIso(rawIso)
                }

                if featureName == "SOMALILAND" {
                    name = "Somalia"
                }
            }

            guard let isoCode = iso else { continue }

            if countryNamesByISO[isoCode] == nil {
                countryNamesByISO[isoCode] = name
            }

            for geometry in feature.geometry {

                // Keep ALL rings (Polygon + MultiPolygon)
                if let polygon = geometry as? MKPolygon {
                    countryPolygonsByISO[isoCode, default: []].append(polygon)
                }
                else if let multiPolygon = geometry as? MKMultiPolygon {
                    for polygon in multiPolygon.polygons {
                        countryPolygonsByISO[isoCode, default: []].append(polygon)
                    }
                }
            }
        }

        var finalPolygons: [CountryPolygon] = []

        for (isoCode, polygons) in countryPolygonsByISO {


            guard !polygons.isEmpty else { continue }

            let countryPolygon = CountryPolygon(polygons)
            countryPolygon.isoCode = isoCode
            countryPolygon.countryName = countryNamesByISO[isoCode]

            finalPolygons.append(countryPolygon)
        }

        return finalPolygons
    }
}
