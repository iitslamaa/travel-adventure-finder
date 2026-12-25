#!/usr/bin/env python3
"""Offline geometry + actual MapKit decoder/renderer regression test (macOS).

Run in a Python environment containing shapely==2.1.2; the Swift executable
uses the real production loader and Apple MapKit, not mock polygons.
"""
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
simple = {f["properties"].get("ISO_A2"): f for f in json.loads(SIMPLE.read_text())["features"]}
full = {f["properties"].get("ISO_A2"): f for f in json.loads(FULL.read_text())["features"]}

def vertex_count(g):
    polys = [g] if g.geom_type == "Polygon" else list(g.geoms)
    return sum(len(p.exterior.coords) + sum(len(r.coords) for r in p.interiors) for p in polys)

assert document["type"] == "FeatureCollection"
assert len(features) == len(document["features"]) == 63
assert set(features) <= seeds
assert RESOURCE.stat().st_size < 500_000
assert {"AL", "US", "NZ", "CN", "FR", "RU", "CY"}.isdisjoint(features), "legacy map behavior must remain"
attributed = {iso for iso, f in features.items() if f["properties"]["source"] == "geoBoundaries"}
assert len(attributed) == 13 and {"AW", "AD", "MT", "VA"} <= attributed
credits = (ROOT / "map-boundary-credits.html").read_text()
for iso, f in features.items():
    g = shape(f["geometry"])
    s = shape(simple[iso]["geometry"])
    assert g.geom_type in {"Polygon", "MultiPolygon"} and g.is_valid and not g.is_empty, iso
    x0, y0, x1, y1 = g.bounds
    assert -180 <= x0 <= x1 <= 180 and -90 <= y0 <= y1 <= 90, iso
    assert vertex_count(s) < vertex_count(g) <= 2500, iso
    if iso not in attributed:
        # Same original source, no political boundary or coastline changes
        # apart from sub-meter rounding of the bundled coordinates.
        o = shape(full[iso]["geometry"])
        assert math.isclose(g.area, o.area, rel_tol=.0005), iso
        assert g.hausdorff_distance(o) < .000002, iso
    else:
        assert f'({iso})' in credits and f["properties"]["source_sha256"], iso

assert vertex_count(shape(features["AW"]["geometry"])) > 400
assert vertex_count(shape(features["AD"]["geometry"])) > 200
assert len(shape(features["MT"]["geometry"]).geoms) >= 2, "Gozo and Malta must both remain"
print(f"PASS: {len(features)} valid compact country geometries; {len(attributed)} attributed higher-resolution sources")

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
        var count = 0
        for arg in args {
            let parts = arg.split(separator: ":")
            let iso = String(parts[0])
            let expected = Int(parts[1])!
            guard let boundary = WorldGeoJSONLoader.detailBoundary(for: iso.lowercased()) else {
                fatalError("Missing detailed polygon for \(iso)")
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
                let renderer = MKPolygonRenderer(polygon: polygon)
                renderer.createPath()
                precondition(renderer.path != nil && !renderer.path.isEmpty, "Empty render path: \(iso)")
            }
            count += 1
        }
        precondition(WorldGeoJSONLoader.detailBoundary(for: "AL") == nil)
        precondition(WorldGeoJSONLoader.detailBoundary(for: "NZ") == nil)
        precondition(WorldGeoJSONLoader.detailBoundary(for: "zz") == nil)
        print("PASS: real MapKit decoded and produced render paths for \(count) countries")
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
    for path in [RESOURCE, FULL, SIMPLE]:
        shutil.copy2(path, resources / path.name)
    test = tmp / "main.swift"
    test.write_text(harness)
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-module-cache-path", str(tmp / "ModuleCache"),
                    "-framework", "MapKit", str(SOURCE), str(test), "-o", str(executable)], check=True)
    args = [f"{iso}:{vertex_count(shape(f['geometry']))}:{int(iso in attributed)}" for iso, f in features.items()]
    subprocess.run([str(executable), *args], check=True)
    (resources / RESOURCE.name).unlink()
    subprocess.run([str(executable), "--missing"], check=True)
