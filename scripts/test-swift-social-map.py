#!/usr/bin/env python3
"""Verify social map geometry and all marker anchors using real Apple MapKit."""
import json
import plistlib
import shutil
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
IOS = ROOT / "apps/ios/TravelScoreriOS"
SOURCE = IOS / "Features/Seasonality/Support/WorldGeoJSONLoader.swift"
VIEW = IOS / "Features/Social/Views/FriendMapView.swift"
GEO = ROOT / "apps/mobile/assets/geo"
RES = IOS / "App/Resources"
codes = sorted(c["iso2"] for c in json.loads((RES / "country_bootstrap.json").read_text()))
assert len(codes) == 250
catalog = json.loads((RES / "Localizable.xcstrings").read_text())["strings"]
assert set(catalog["social.map.include_me"]["localizations"]) == set(catalog["social.map.roots"]["localizations"])
assert all(v["stringUnit"]["value"] for v in catalog["social.map.include_me"]["localizations"].values())
view = VIEW.read_text()
assert "@State private var includeSelf = true" in view
assert "ids.union([userID])" in view
assert "includeSelf: includeSelf" in view
settled = view.split("func mapView(_ mapView: MKMapView, regionDidChangeAnimated",1)[1].split("func mapView(",1)[0]
assert "abs(log(width / previous)) > 0.08" in settled
assert "setNeedsDisplay()" in settled
assert not any(action in settled for action in ("removeOverlays", "addOverlays", "removeAnnotations", "addAnnotations", "setRegion", "updateOverlays", "updateMarkers"))
assert "renderer.createPath()" in view
assert "map.removeOverlays(map.overlays)" not in view
assert "map.removeAnnotations(displayedMarkers)" not in view
assert 'clusteringIdentifier = "friend-country"' in view
assert "MKClusterAnnotation" in view
assert "CountryLandOverlayRenderer(overlay: polygon)" in view
assert "MKMapRect.world.width * 0.005" not in view
print("PASS: localized default-on self filter, stable annotations, native clusters, no size-based highlight exclusion", flush=True)

harness = r'''
import Foundation
import MapKit

private enum FriendMapLayer: CaseIterable { case visited, bucket, home }
private struct Profile { let id: UUID }

// SNAPSHOT_IMPLEMENTATION

@main struct SocialGeometryTests {
    static func main() {
        let me = Profile(id: UUID()), friend = Profile(id: UUID())
        let memberships = ["QA": [me], "NO": [friend, me], "VN": [friend]]
        let snapshot = FriendMapSnapshot(friendIDs: [friend.id], userID: me.id,
            byLayer: Dictionary(uniqueKeysWithValues: FriendMapLayer.allCases.map { ($0, memberships) }))
        for layer in FriendMapLayer.allCases {
            let all = snapshot.people(layer: layer, includeSelf: true)
            let friends = snapshot.people(layer: layer, includeSelf: false)
            precondition(all["QA"]?.count == 1 && all["NO"]?.count == 2)
            precondition(friends["QA"] == nil && friends["NO"]?.count == 1 && friends["VN"]?.count == 1)
            for code in memberships.keys {
                for include in [true, false] {
                    let onMap = snapshot.people(layer: layer, includeSelf: include)[code] ?? []
                    precondition(onMap.map(\.id) == snapshot.people(in: code, layer: layer, includeSelf: include).map(\.id))
                }
            }
        }
        precondition(snapshot.friendCount == 1)
        print("PASS: signed-in person appears once across all layers; toggle removes self-only highlights and matches country sheet counts")
        let started = Date()
        let geometry = WorldGeoJSONLoader.socialMapGeometry()
        let anchors = WorldGeoJSONLoader.socialMapAnchors(for: geometry)
        let byCode = Dictionary(grouping: geometry, by: { $0.isoCode ?? "" })
        let codes = Array(CommandLine.arguments.dropFirst())
        for code in codes {
            guard let shapes = byCode[code], let coordinate = anchors[code] else {
                fatalError("Missing social boundary or anchor: \(code)")
            }
            precondition(CLLocationCoordinate2DIsValid(coordinate), code)
            let point = MKMapPoint(coordinate)
            precondition(shapes.flatMap(\.polygons).contains {
                WorldGeoJSONLoader.contains(point, polygon: $0)
            }, "Anchor not inside country: \(code)")
            for polygon in shapes {
                let renderer = CountryLandOverlayRenderer(overlay: polygon)
                renderer.createPath()
                precondition(renderer.path != nil && !renderer.path.isEmpty, "No rendered path for \(code)")
                // Check actual fill containment, not just a nonempty path.
                // The country's interior marker must be within the filled path.
                if polygon.polygons.contains(where: { WorldGeoJSONLoader.contains(point, polygon: $0) }) {
                    precondition(renderer.path.contains(renderer.point(for: point), using: .evenOdd), "Unfilled marker interior: \(code)")
                }
            }
            if let detail = WorldGeoJSONLoader.detailBoundary(for: code) {
                precondition(shapes.allSatisfy(\.isFocusedDetail), "Ignored precise geometry for \(code)")
                precondition(shapes.flatMap(\.polygons).reduce(0) { $0 + $1.pointCount } ==
                             detail.polygons.reduce(0) { $0 + $1.pointCount }, code)
            }
        }
        // Every individual land component (not just each country's main
        // anchor) must remain fillable, including the tiny atolls.
        var components = 0
        var rasterTested = 0
        for country in geometry {
            let renderer = CountryLandOverlayRenderer(overlay: country)
            renderer.createPath()
            renderer.fillColor = .white
            for polygon in country.polygons {
                let single = CountryPolygon([polygon]); single.isoCode = "ZZ"
                let code = country.isoCode ?? "?"
                guard let location = WorldGeoJSONLoader.socialMapAnchors(for: [single])["ZZ"] else {
                    fatalError("No interior for \(code)")
                }
                let p = renderer.point(for: MKMapPoint(location))
                precondition(renderer.path.contains(p, using: .evenOdd), "Missing land component for \(code)")
                components += 1
                let extent = polygon.boundingMapRect
                for span in [MKMapRect.world.width, MKMapRect.world.width / 12, max(extent.width, extent.height) * 1.5] {
                    let zoom = 400 / span
                    // At this scale a subpixel island is located by its
                    // photo/cluster rather than an artificial larger polygon.
                    guard min(extent.width, extent.height) * zoom >= 3 else { continue }
                    let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                        bytesPerRow: 1, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
                    ctx.setFillColor(gray: 0, alpha: 1)
                    ctx.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
                    ctx.setShouldAntialias(false)
                    ctx.translateBy(x: 0.5, y: 0.5)
                    ctx.scaleBy(x: zoom, y: zoom)
                    ctx.translateBy(x: -p.x, y: -p.y)
                    ctx.setFillColor(gray: 1, alpha: 1)
                    let mp = MKMapPoint(location)
                    let tile = MKMapRect(x: mp.x - 0.5 / zoom, y: mp.y - 0.5 / zoom, width: 1 / zoom, height: 1 / zoom)
                    precondition(renderer.canDraw(tile, zoomScale: zoom))
                    renderer.draw(tile, zoomScale: zoom, in: ctx)
                    precondition(ctx.data!.load(as: UInt8.self) != 0, "Missing rendered interior for \(code) at span \(span)")
                    rasterTested += 1
                }
            }
        }
        print("PASS: \(components) independent land components, \(rasterTested) visible-scale raster fills")
        let qatar = byCode["QA"]!
        precondition(qatar.allSatisfy(\.isFocusedDetail), "Qatar used coarse geometry")
        precondition(qatar.contains { max($0.boundingMapRect.width, $0.boundingMapRect.height) < MKMapRect.world.width * 0.005 },
                     "Test no longer exercises old small-country cutoff")
        for code in ["DE", "QA", "NO", "VN", "BB", "BL", "CX", "GI"] {
            let coordinate = anchors[code]!
            print("\(code): \(coordinate.latitude), \(coordinate.longitude), \(byCode[code]!.flatMap(\.polygons).reduce(0) { $0 + $1.pointCount }) vertices")
        }
        // A polygon with a central hole: the authoritative hit test and
        // anchor may never place a country photo in that excluded area.
        let origin = 130_000_000.0
        func p(_ x: Double, _ y: Double) -> MKMapPoint { MKMapPoint(x: origin + x, y: origin + y) }
        let outer = [p(10000, 10000), p(20000, 10000), p(20000, 20000), p(10000, 20000)]
        let inner = [p(13000, 13000), p(17000, 13000), p(17000, 17000), p(13000, 17000)]
        let hole = MKPolygon(points: inner, count: inner.count)
        let land = MKPolygon(points: outer, count: outer.count, interiorPolygons: [hole])
        let fake = CountryPolygon([land]); fake.isoCode = "ZZ"
        let fakeAnchor = WorldGeoJSONLoader.socialMapAnchors(for: [fake])["ZZ"]!
        precondition(WorldGeoJSONLoader.contains(MKMapPoint(fakeAnchor), polygon: land))
        precondition(!WorldGeoJSONLoader.contains(p(15000, 15000), polygon: land))
        let holeRenderer = CountryLandOverlayRenderer(overlay: fake)
        holeRenderer.createPath()
        precondition(!holeRenderer.path.contains(holeRenderer.point(for: p(15000, 15000)), using: .evenOdd))
        precondition(holeRenderer.path.contains(holeRenderer.point(for: p(11000, 11000)), using: .evenOdd))
        print("PASS: \(codes.count) country overlay paths and interior marker anchors; hole respected; \(geometry.count) grouped overlays; elapsed \(Date().timeIntervalSince(started))s")
    }
}
'''
with tempfile.TemporaryDirectory(prefix="taf-social-map-qa-") as root:
    tmp = Path(root)
    app = tmp / "MapQA.app/Contents"
    exe = app / "MacOS/MapQA"
    resources = app / "Resources"
    exe.parent.mkdir(parents=True)
    resources.mkdir()
    with (app / "Info.plist").open("wb") as f:
        plistlib.dump({"CFBundleIdentifier": "com.travelaf.socialmapqa", "CFBundleExecutable": "MapQA",
                       "CFBundleName": "MapQA", "CFBundlePackageType": "APPL"}, f)
    for source in [*sorted(RES.glob("country_detail_boundaries*.geo.json")), GEO / "travelaf.world.simplified.geo.json"]:
        shutil.copy2(source, resources / source.name)
    test = tmp / "main.swift"
    snapshot_source = view.split("private struct FriendMapSnapshot {", 1)[1].split("\n@MainActor", 1)[0]
    test.write_text(harness.replace("// SNAPSHOT_IMPLEMENTATION", "private struct FriendMapSnapshot {" + snapshot_source))
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-module-cache-path", str(tmp / "ModuleCache"),
                    "-framework", "MapKit", str(SOURCE), str(test), "-o", str(exe)], check=True)
    subprocess.run([str(exe)] + codes, check=True)
