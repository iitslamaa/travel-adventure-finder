#!/usr/bin/env python3
"""Offline geometry + actual MapKit decoder/renderer regression test (macOS).

Run in a Python environment containing shapely==2.1.2; the Swift executable
uses the real production loader and Apple MapKit, not mock polygons.
"""
import importlib.util
import json
import math
import plistlib
import shutil
import subprocess
import tempfile
from pathlib import Path
from shapely.geometry import shape

ROOT = Path(__file__).resolve().parents[1]
IOS = ROOT / "apps/ios/TravelScoreriOS"
RESOURCE = IOS / "App/Resources/country_detail_boundaries.geo.json"
SOURCE = IOS / "Features/Seasonality/Support/WorldGeoJSONLoader.swift"
GEO = ROOT / "apps/mobile/assets/geo"
FULL = GEO / "travelaf.world.full.geo.json"
SIMPLE = GEO / "travelaf.world.simplified.geo.json"
document = json.loads(RESOURCE.read_text())
features = {f["properties"]["ISO_A2"]: f for f in document["features"]}
seeds = {s["iso2"] for s in json.loads((ROOT / "apps/web/data/seeds/countries.json").read_text())}
# Use the generator's ISO grouping, then independently measure every
# candidate geometry and the real MapKit runtime against the app catalog.
spec = importlib.util.spec_from_file_location("generator", ROOT / "scripts/generate-swift-detail-boundaries.py")
generator = importlib.util.module_from_spec(spec)
spec.loader.exec_module(generator)
simple = generator.natural_earth_features(SIMPLE)
full = generator.natural_earth_features(FULL)
bootstrap = {s["iso2"] for s in json.loads((IOS / "App/Resources/country_bootstrap.json").read_text())}
assert seeds == bootstrap and len(seeds) == 250
assert seeds <= full.keys(), "missing full dataset country"
assert seeds <= simple.keys(), "missing simplified dataset country"

def vertex_count(g):
    polys = [g] if g.geom_type == "Polygon" else list(g.geoms)
    return sum(len(p.exterior.coords) + sum(len(r.coords) for r in p.interiors) for p in polys)

assert document["type"] == "FeatureCollection"
assert len(features) == len(document["features"]) >= 160
assert set(features) <= seeds
assert RESOURCE.stat().st_size < 3_000_000
assert {"AL", "US", "NZ", "CN", "FR", "RU", "CY"}.isdisjoint(features), "legacy map behavior must remain"
geoboundaries = {iso for iso, f in features.items() if f["properties"]["source"] == "geoBoundaries"}
attributed = {iso for iso, f in features.items() if f["properties"]["source"] != "Natural Earth"}
assert geoboundaries == set(generator.HIGH_RES)
assert attributed == geoboundaries | set(generator.ABS_NAMES)
assert {"BB", "BL", "CX", "GI", "CC", "NF", "DM", "KN"} <= attributed
credits = (ROOT / "map-boundary-credits.html").read_text()
for iso, f in features.items():
    g = shape(f["geometry"])
    s = shape(simple[iso]["geometry"])
    assert g.geom_type in {"Polygon", "MultiPolygon"} and g.is_valid and not g.is_empty, iso
    x0, y0, x1, y1 = g.bounds
    assert -180 <= x0 <= x1 <= 180 and -90 <= y0 <= y1 <= 90, iso
    assert vertex_count(s) < vertex_count(g) <= (4000 if iso in generator.ISLAND_GROUPS else 2500), iso
    if iso not in attributed:
        # Same original source, with only bounded screen-level simplification.
        o = shape(full[iso]["geometry"])
        assert math.isclose(g.area, o.area, rel_tol=.036), iso
        assert g.symmetric_difference(o).area / o.area < .09, iso
    else:
        assert f'({iso})' in credits and f["properties"]["source_sha256"], iso
    if (focus := f["properties"].get("preview_focus")):
        assert len(focus) == 4 and focus[0] < focus[2] and focus[1] < focus[3], iso

for iso in ["BB", "BL", "CX", "GI"]:
    assert vertex_count(shape(features[iso]["geometry"])) > 200, iso
    assert features[iso]["properties"]["source"] != "Natural Earth"
# The new land sources are geographically plausible independently of
# the bad old outlines (which should not be used as ground truth).
assert features["BL"]["properties"]["preview_focus"]
assert vertex_count(shape(features["AW"]["geometry"])) > 400
assert vertex_count(shape(features["AD"]["geometry"])) > 200
assert len(shape(features["MT"]["geometry"]).geoms) >= 2, "Gozo and Malta must both remain"
assert len(shape(features["UM"]["geometry"]).geoms) == len(shape(full["UM"]["geometry"]).geoms)
assert len(shape(features["MV"]["geometry"]).geoms) >= 150
assert len(shape(features["AG"]["geometry"]).geoms) >= 3
assert len(shape(features["TV"]["geometry"]).geoms) >= 9
assert len(shape(features["ID"]["geometry"]).geoms) >= 190
print(f"PASS: {len(features)} valid higher-precision country geometries; {len(attributed)} attributed higher-resolution sources")
print(f"PASS: {len(seeds)} catalog countries covered by both original datasets with explicit UM separation")

# Supplemental datasets must stay separate and override only the audited locations.
extras = [RES for RES in (RESOURCE.with_name("country_detail_boundaries_extra.geo.json"),
                          RESOURCE.with_name("country_detail_boundaries_odbl.geo.json"))]
override_features = {}
for path in extras:
    collection = json.loads(path.read_text())
    for f in collection["features"]:
        iso = f["properties"]["ISO_A2"]
        assert iso not in override_features and iso in features, iso
        g = shape(f["geometry"])
        assert g.is_valid and not g.is_empty, iso
        assert vertex_count(g) > vertex_count(shape(features[iso]["geometry"])), iso
        assert f["properties"]["source_sha256"] and f["properties"]["license"], iso
        if path.name.endswith("_odbl.geo.json"):
            assert "ODbL" in collection["license"] and "Open Database License" in f["properties"]["license"], iso
        else:
            assert "Open Database License" not in f["properties"]["license"], iso
        assert f"({iso})" in credits, iso
        override_features[iso] = f
assert set(override_features) == set("BH BV GD GG GP HM JE KM LI MC MF MO NR NU SG SM SX TC TK VC VI WS".split())
assert shape(override_features["MF"]["geometry"]).intersection(shape(override_features["SX"]["geometry"])).area < 1e-9
for iso, coords in {"VI":[(-64.75,17.73),(-64.93,18.34),(-64.73,18.34)],
                    "HM":[(73.50,-53.10),(72.60,-53.04)],
                    "TK":[(-172.50,-8.55),(-171.85,-9.17),(-171.22,-9.39)]}.items():
    # All major island groups remain represented within a small local radius.
    from shapely.geometry import Point
    geometry = shape(override_features[iso]["geometry"])
    for lon,lat in coords:
        assert geometry.distance(Point(lon,lat)) < .12, (iso,lon,lat)
effective = features | override_features
print(f"PASS: {len(override_features)} additional higher-precision destinations; separate attribution and land coverage")

harness = r'''
import Foundation
import MapKit

@main struct DetailMapTests {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args == ["--missing"] {
            precondition(WorldGeoJSONLoader.detailBoundary(for: "AW") == nil)
            precondition(WorldGeoJSONLoader.loadPolygons().contains { $0.isoCode == "AW" })
            precondition(WorldGeoJSONLoader.loadPolygons(selectedIso: "AD").contains { $0.isoCode == "AD" })
            print("PASS: missing detail resource retains legacy simplified and full fallbacks")
            return
        }
        let overview = WorldGeoJSONLoader.loadPolygons()
        let fullWorld = WorldGeoJSONLoader.loadPolygons(selectedIso: "UM")
        for world in [overview, fullWorld] {
            let um = world.first { $0.isoCode == "UM" }!
            let us = world.first { $0.isoCode == "US" }!
            precondition(um.polygons.count >= 9, "UM missing islands")
            for island in um.polygons {
                precondition(!us.polygons.contains { $0.boundingMapRect.intersects(island.boundingMapRect) }, "UM geometry duplicated under USA")
            }
        }
        let start = Date()
        precondition(WorldGeoJSONLoader.detailBoundary(for: "AW") != nil)
        print("Detail resource first decode: \(Int(Date().timeIntervalSince(start) * 1000)) ms on this Mac")
        var count = 0
        var legacyCount = 0
        for arg in args {
            let parts = arg.split(separator: ":")
            let iso = String(parts[0])
            let expected = Int(parts[1])!
            precondition(overview.contains { $0.isoCode == iso }, "No overview for \(iso)")
            precondition(fullWorld.contains { $0.isoCode == iso }, "No full world geometry for \(iso)")
            let overlays = CountryMapRegionResolver.overlays(for: iso)
            let focused = WorldGeoJSONLoader.focusedPolygons(for: iso)
            precondition(!focused.isEmpty && focused.allSatisfy { $0.isoCode == iso }, "Missing world zoom for \(iso)")
            if ["BB", "BL", "CX", "GI"].contains(iso) {
                precondition(WorldGeoJSONLoader.hasReliableCloseUpBoundary(for: iso), iso)
                precondition(focused.allSatisfy { $0.isFocusedDetail }, "World map regressed to coarse boundary \(iso)")
                precondition(focused.flatMap(\.polygons).reduce(0) { $0 + $1.pointCount } > 200, iso)
            }
            if let detail = WorldGeoJSONLoader.detailBoundary(for: iso) {
                let worldPoints = focused.flatMap(\.polygons).reduce(0) { $0 + $1.pointCount }
                let detailPoints = detail.polygons.reduce(0) { $0 + $1.pointCount }
                precondition(worldPoints == detailPoints, "World and detail geometry diverged: \(iso)")
                for polygon in focused {
                    let renderer = CountryLandOverlayRenderer(overlay: polygon)
                    renderer.createPath()
                    precondition(renderer.path != nil && !renderer.path.isEmpty, iso)
                }
            }
            precondition(!overlays.isEmpty, "Missing detail overlay for \(iso)")
            for overlay in overlays {
                let rect = overlay.boundingMapRect
                precondition(!rect.isEmpty && !rect.isNull && rect.width.isFinite && rect.height.isFinite, iso)
                let renderer: MKOverlayPathRenderer
                if let polygon = overlay as? MKPolygon {
                    renderer = CountryLandOverlayRenderer(overlay: polygon)
                } else if let polygon = overlay as? MKMultiPolygon {
                    renderer = CountryLandOverlayRenderer(overlay: polygon)
                } else { fatalError("Unknown overlay for \(iso)") }
                renderer.createPath()
                precondition(renderer.path != nil && !renderer.path.isEmpty, "Empty render path: \(iso)")
            }
            if let region = CountryMapRegionResolver.regionOverride(for: iso) {
                precondition(CLLocationCoordinate2DIsValid(region.center) && region.span.latitudeDelta > 0 && region.span.longitudeDelta > 0, iso)
            } else {
                let fitted = CountryMapRegionResolver.fittedRect(for: iso, overlays: overlays)!
                precondition(!fitted.isNull && !fitted.isEmpty && fitted.width.isFinite && fitted.height.isFinite, "Invalid camera rect: \(iso)")
                if ["NZ", "FJ"].contains(iso) {
                    precondition(fitted.width < MKMapRect.world.width / 8, "Dateline zoomed out to world: \(iso)")
                }
                if !["US", "FR", "NZ", "FJ", "RU"].contains(iso) && WorldGeoJSONLoader.detailBoundary(for: iso)?.previewRect == nil {
                    precondition(overlays.allSatisfy { fitted.contains($0.boundingMapRect) }, "Clipped unwrapped geometry: \(iso)")
                }
            }
            if expected == 0 {
                precondition(WorldGeoJSONLoader.detailBoundary(for: iso) == nil, iso)
                legacyCount += 1
                continue
            }
            guard let boundary = WorldGeoJSONLoader.detailBoundary(for: iso.lowercased()) else {
                fatalError("Missing detailed polygon for \(iso)")
            }
            if let rect = boundary.previewRect {
                precondition(!rect.isEmpty && !rect.isNull && overlays.contains { $0.boundingMapRect.intersects(rect) }, "Empty map focus: \(iso)")
            }
            precondition(boundary.usesGeoBoundaries == (parts[2] == "1"), iso)
            let detailPoints = boundary.polygons.reduce(0) {
                $0 + $1.pointCount + ($1.interiorPolygons ?? []).reduce(0) { $0 + $1.pointCount }
            }
            // MKGeoJSONDecoder may omit each closed ring's duplicate endpoint.
            let ringCount = boundary.polygons.count + boundary.polygons.reduce(0) {
                $0 + ($1.interiorPolygons?.count ?? 0)
            }
            precondition(detailPoints >= expected - ringCount && detailPoints <= expected, "\(iso) \(detailPoints) vs \(expected)")
            precondition(overview.contains { $0.isoCode == iso }, iso)
            for polygon in boundary.polygons {
                let rect = polygon.boundingMapRect
                precondition(!rect.isEmpty && !rect.isNull, iso)
                let renderer = CountryLandOverlayRenderer(overlay: polygon)
                renderer.createPath()
                precondition(renderer.path != nil && !renderer.path.isEmpty, "Empty render path: \(iso)")
            }
            count += 1
        }
        precondition(WorldGeoJSONLoader.detailBoundary(for: "AL") == nil)
        precondition(WorldGeoJSONLoader.detailBoundary(for: "NZ") == nil)
        precondition(WorldGeoJSONLoader.detailBoundary(for: "zz") == nil)
        for iso in "BH BV GD GG GP HM JE KM LI MC MF MO NR NU SG SM SX TC TK VC VI WS".split(separator: " ").map(String.init) {
            precondition(WorldGeoJSONLoader.hasReliableCloseUpBoundary(for: iso), "Vetted boundary should be shaded: \(iso)")
        }
        print("PASS: all selected world map polygons match the detail source; unsafe close-up outlines are suppressed")
        print("PASS: real MapKit decoded and rendered all \(count + legacyCount) country detail overlays (\(count) precise; \(legacyCount) legacy)")
        print("PASS: UM appears separately in both shared world map resolutions; no duplicated USA polygons")
    }
}
'''

with tempfile.TemporaryDirectory(prefix="taf-map-qa-") as directory:
    tmp = Path(directory)
    app = tmp / "MapQA.app/Contents"
    executable = app / "MacOS/MapQA"
    resources = app / "Resources"
    executable.parent.mkdir(parents=True)
    resources.mkdir()
    with (app / "Info.plist").open("wb") as f:
        plistlib.dump({"CFBundleIdentifier": "com.travelaf.mapqa", "CFBundleExecutable": "MapQA",
                       "CFBundleName": "MapQA", "CFBundlePackageType": "APPL"}, f)
    for path in [RESOURCE, *extras, FULL, SIMPLE]:
        shutil.copy2(path, resources / path.name)
    test = tmp / "main.swift"
    resolver = (IOS / "Features/CountryDetail/Views/CountryDetailView.swift").read_text().split("enum CountryMapRegionResolver", 1)[1]
    test.write_text(harness + "\nenum CountryMapRegionResolver" + resolver)
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-module-cache-path", str(tmp / "ModuleCache"),
                    "-framework", "MapKit", str(SOURCE), str(test), "-o", str(executable)], check=True)
    args = [f"{iso}:{vertex_count(shape(effective[iso]['geometry'])) if iso in effective else 0}:{int(iso in effective and effective[iso]['properties']['source'] == 'geoBoundaries')}" for iso in sorted(seeds)]
    subprocess.run([str(executable), *args], check=True)
    for path in [RESOURCE, *extras]:
        (resources / path.name).unlink()
    subprocess.run([str(executable), "--missing"], check=True)
