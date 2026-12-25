//
//  WorldGeoJSONLoader.swift
//


import Foundation
import MapKit

class CountryPolygon: MKMultiPolygon {
    var isoCode: String?
    var countryName: String?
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
    }

    private struct DetailProperties: Decodable {
        let ISO_A2: String
        let source: String
        let preview_focus: [Double]?
    }

    private static let cachedDetailBoundaries: [String: DetailBoundary] = {
        guard let url = Bundle.main.url(forResource: "country_detail_boundaries", withExtension: "geo.json"),
              let data = try? Data(contentsOf: url),
              let objects = try? MKGeoJSONDecoder().decode(data) else {
            return [:]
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
