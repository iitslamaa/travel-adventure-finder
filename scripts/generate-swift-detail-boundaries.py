#!/usr/bin/env python3
"""Build a small, detail-card-only GeoJSON. Requires shapely==2.1.2.

The world overview resources stay byte-for-byte unchanged. Countries with
visibly distorted or incomplete outlines and a reliable source get an override; everything else keeps the
existing detail-map behavior. Fetch optional, pinned geoBoundaries gbOpen
sources into a local cache (not the app) with --fetch if needed.
"""
import argparse
import hashlib
import html
import json
import math
from pathlib import Path
import urllib.request
from collections import defaultdict

from shapely import make_valid
from shapely.affinity import scale
from shapely.geometry import Polygon, mapping, shape
from shapely.ops import unary_union

ROOT = Path(__file__).resolve().parents[1]
FULL = ROOT / "apps/mobile/assets/geo/travelaf.world.full.geo.json"
SIMPLE = ROOT / "apps/mobile/assets/geo/travelaf.world.simplified.geo.json"
SEEDS = ROOT / "apps/web/data/seeds/countries.json"
OUTPUT = ROOT / "apps/ios/TravelScoreriOS/App/Resources/country_detail_boundaries.geo.json"
CREDITS = ROOT / "map-boundary-credits.html"
REVISION = "8ce2700661a28ee944350e2b329bbabb58d2ff83"
# Explicit, license-checked sources. ODbL and sources with coverage conflicts
# (e.g. the incomplete US Virgin Islands geometry) are deliberately not used.
HIGH_RES = {
    "AW": "ABW", "AD": "AND", "AI": "AIA", "BM": "BMU",
    "BB": "BRB", "BL": "BLM", "DM": "DMA", "GI": "GIB", "KN": "KNA",
    "CW": "CUW", "FO": "FRO", "GU": "GUM", "KY": "CYM",
    "LC": "LCA", "MS": "MSR", "MT": "MLT", "VA": "VAT", "VG": "VGB",
}
# (metadata SHA-256, geometry SHA-256) for the pinned source revision.
SOURCE_SHA256 = {
    "BRB": ("12136b7a8f06b11fce4b0bb337428e4d046cb37624e38eeb8f752ef39c003f45", "ba0b05fa020e9c41c863e12536408edfbb362877f8fe52f8dd6235c7ee150419"),
    "BLM": ("7e329dd446fbaaada4b17487b87d7eb35f7cfddca2a551c5847f6bede910fcd5", "0d591be3c50817bdfc72e78ba071225d4e11b9cc361199a1e1b4dae26ffe9f8c"),
    "DMA": ("9e5f156813052409fb878a27f6cf2f2ca1421626a87f93d6fb94316bb3ed31f5", "3816b95a8cc9b1587a6317e091884654051a2d9c38d222037005dcd3b3d1e5ae"),
    "GIB": ("f433cd55c02dcc4824399a723b566b30dba0d0ee237898cbb3ebfa0126c0bd68", "66b89469a4956ab5946999b5f5d65c9bb26fea02349a08e2575227703de30ebc"),
    "KNA": ("7e1b4bbbf6fd8c1736c4c0ed16a5b248106ff1f6f03696b32635162b0df9840d", "7de139b327f1e0503d67b45284d80d9d885a73bd96c824c9abc407ec3b1ebd96"),
    "ABW": ("e98b290f72de1401ea5f52f8e0d302816e8a5e13a833efa3d7b0bc33a04c79cc", "6d09b2aa3891065cb63b6cb4d8232325504a617d91f28c17c60a51647955f0a6"),
    "AIA": ("fe43fc458aad5d63a34367c30af121b1a6bfeed9042efeae00417cc08eb35fbb", "6fa5dff75ac3ab9d8064c46a5b6ec1d4e307e67d033d100f0a4a6f4b3aac1237"),
    "AND": ("e9e16ebe0c705786674d7e9e1d96be49ec7c817b0fe54d2de128a36606eae610", "6cb835ac2a6a2fffe8b81f08b4a3dc366adac4083e61cbe9918bd0ab795234b1"),
    "BMU": ("126af354716c4dd0984f70a291d38490c01c601fc06cac6e7cec5281385df580", "9ebb77a75466545b591e493b66c44bb82830069df2b2c375d9a17e679be601fe"),
    "CUW": ("a215fe44525c8a7d6b14e2638c15f53eed4243cb435b7f19d22cf92240f19c25", "1ecf3b51b28891da666adc6e85706d5dcc71a081162559d2c5474be1ee07efaa"),
    "CYM": ("2ce01b2d3719a38327fbff2f6894f523fe3bd59e345525d4e09c726c6601765b", "8aee73a84eb6bf37f554fa9bbb372ceea124d36023487539ab024e28ae5f4886"),
    "FRO": ("7241a23bfc5bc43de9ce37ab901f1b3453d768008ecfca9fc6122c552eca10f2", "06ce2e2560fcc2751f08338580e80690e51b24411cdbf67c07a5792fccbde211"),
    "GUM": ("ae705f4abaa46c32d57f90b5519c541fc442b0092cd563c6b3dbbec16b6650de", "441d02c529acc049a7ef7cb0842ff1acf0eaa1bbd884a1fc55234fdcaf839400"),
    "LCA": ("a9e0011678def505c8f249deaaf22e7f39b85a7c6c570e278be1816e9237e157", "dd371a300ecf188ed01d9629a1bde349e5c019893689e87b76d5bec542ce4e81"),
    "MLT": ("90464d2af58f6e870c56ce47dbb1f27ed10d37730df2d134ff9491857009c059", "6fdd6eac31cb0c76f29a119731f0705c7e4cc46459ba8ad11e7d85539e0bcb5b"),
    "MSR": ("51f51024e130ab48591c6f5776b60035b8a7f6e6f8c8b7001a11f15048c1d484", "b9eb4cd0cc47b22f108a17705b79a0b4cb7a955f57a41a9eac82b9e399319767"),
    "VAT": ("5828e68d2802924eb235888b2fbcd59c46f17f0e6de379bf6aca6bb76da124f5", "7deb521dbc378d5bce40dda500caca3addc1adcaea0d56658f4121a13bad7def"),
    "VGB": ("2c8db67172afb7f0313833ad1f9e08e56fd00a216c547a20992a241a6f32092e", "e20fb152ad0c1a7a8d940088938973a208b4cc08c8a3121dc885db2ac014e8e6"),
}
# Keep disputed/combined boundary presentation unchanged. The detail map
# uses the same dataset, never substitutes new political claims.
EXCLUDED = {"CY", "SO"}
# Keep specific larger-map framing/rendering stable unless there is a known
# missing island or wrong geometry issue.
LEGACY_STABLE = {"US", "NZ", "CN", "FR", "RU", "AQ", "CA"}
# Use the original geometry for archipelagos even when widely dispersed;
# the world resource has discarded many islands.
ISLAND_GROUPS = set("AS BQ BS CK CV FJ FM GS ID KI MH MP MU MV NC PF PN PW SC SH SJ TF TO TV UM VU".split())
MAX_SPAN_DEGREES = 2.5
MAX_VERTICES = 2_500
MAX_COMPONENTS = 200
MAX_ISLAND_VERTICES = 4_000
# ABS ASGS Edition 3, 2021 statistical-area land boundaries.
# Query only the three islands and their public geographic identifiers.
ABS_URL = ("https://services-ap1.arcgis.com/ypkPEy1AmwPKGNNv/ArcGIS/rest/services/"
           "ABS_2021_Census_G01_SA2/FeatureServer/0/query?"
           "where=sa2_name_2021%20IN%20%28%27Christmas%20Island%27%2C%27Cocos%20%28Keeling%29%20Islands%27%2C%27Norfolk%20Island%27%29"
           "&outFields=sa2_code_2021%2Csa2_name_2021%2Carea_albers_sqkm&returnGeometry=true&outSR=4326&f=geojson")
ABS_SHA256 = "90c4c61f108323fc4545b82bc74a72b0f2dee69b7269d9ff51d1d6505058f713"
ABS_NAMES = {"CX": ("901011001", "Christmas Island"),
             "CC": ("901021002", "Cocos (Keeling) Islands"),
             "NF": ("901041004", "Norfolk Island")}
ABS_LICENSE = "https://www.abs.gov.au/website-privacy-copyright-and-disclaimer"
LICENSES = {
    "Creative Commons Attribution 2.5 Generic": "https://creativecommons.org/licenses/by/2.5/",
    "Public Domain": "https://creativecommons.org/publicdomain/mark/1.0/",
    "Creative Commons Attribution 4.0 (CC BY 4.0)": "https://creativecommons.org/licenses/by/4.0/",
    "Creative Commons Attribution 4.0 International (CC BY 4.0)": "https://creativecommons.org/licenses/by/4.0/",
}

def load(path):
    return json.loads(path.read_text(encoding="utf-8"))

def polygons(geom):
    if geom.geom_type == "Polygon":
        return [geom] if not geom.is_empty else []
    if hasattr(geom, "geoms"):
        return [p for part in geom.geoms for p in polygons(part)]
    return []

def count_vertices(geom):
    return sum(len(p.exterior.coords) + sum(len(r.coords) for r in p.interiors) for p in polygons(geom))

def span(geom):
    x0, y0, x1, y1 = geom.bounds
    return max(x1 - x0, y1 - y0)

def natural_earth_features(path):
    # Group land by the unambiguous ISO fields of the original dataset.
    # Postal codes aren't ISO identifiers (e.g. DZ = Korean DMZ, SG =
    # Siachen Glacier, SB = Serranilla Bank); never use them for detail cards.
    # Preserve the separate catalog entry for United States Minor Outlying Islands.
    groups = defaultdict(list)
    for f in load(path)["features"]:
        if f.get("geometry", {}).get("type") not in {"Polygon", "MultiPolygon"}:
            continue
        p = f["properties"]
        iso = next((v for v in (p.get("ISO_A2"), p.get("ISO_A2_EH"))
                    if isinstance(v, str) and len(v) == 2 and v.isalpha()), None)
        if p.get("ADM0_A3") == "UMI":
            iso = "UM"
        if iso:
            groups[iso].append(f)
    result = {}
    for iso, group in groups.items():
        merged = unary_union([p for f in group for p in polygons(make_valid(shape(f["geometry"])))])
        if not merged.is_empty:
            result[iso] = {"geometry": mapping(merged)}
    return result

def material_distortion(original, simple):
    if original.is_empty or simple.is_empty or not original.area:
        return True
    if original.bounds[2] - original.bounds[0] > 180:
        # Dateline-spanning shapes have misleading longitude extent; use an
        # explicit audited island list instead of this planar metric.
        return False
    lon_scale = max(0.15, math.cos(math.radians(original.centroid.y)))
    a = scale(original, xfact=lon_scale, yfact=1, origin=(0,0))
    b = scale(simple, xfact=lon_scale, yfact=1, origin=(0,0))
    # Symmetric area error and outline distance in approximate points on a
    # standard 220pt map preview. Outlying islands also count toward error.
    return (a.symmetric_difference(b).area / a.area > .08 or
            a.hausdorff_distance(b) / span(a) * 220 > 10)


def source_url(code, suffix):
    return (f"https://media.githubusercontent.com/media/wmgeolab/geoBoundaries/{REVISION}"
            f"/releaseData/gbOpen/{code}/ADM0/geoBoundaries-{code}-ADM0{suffix}")

def cached_source(code, suffix, cache, fetch):
    local = cache / (code + (".metadata.json" if suffix == "-metaData.json" else ".geojson"))
    if fetch:
        cache.mkdir(parents=True, exist_ok=True)
        with urllib.request.urlopen(source_url(code, suffix), timeout=45) as response:
            local.write_bytes(response.read())
    if not local.is_file():
        raise FileNotFoundError(f"Missing pinned source {local}; rerun with --fetch")
    digest = hashlib.sha256(local.read_bytes()).hexdigest()
    expected = SOURCE_SHA256[code][0 if suffix == "-metaData.json" else 1]
    if digest != expected:
        raise ValueError(f"Pinned source checksum mismatch for {local}; use --fetch")
    return load(local), digest

def screen_detail(geom):
    """Topology-preserving simplification, proportional to a 220pt map card.

    Work in local equirectangular coordinates so small high-latitude countries
    are not over-simplified east/west. Simplify at roughly a device pixel, not
    a fixed number of degrees. Don't discard any island large enough to see.
    """
    if geom.is_empty:
        return None
    cy = geom.centroid.y
    lon_scale = max(0.15, math.cos(math.radians(cy)))
    projected = scale(geom, xfact=lon_scale, yfact=1, origin=(0, 0))
    if not projected.is_valid:
        projected = make_valid(projected)
    parts = polygons(projected)
    if not parts:
        return None
    projected = unary_union(parts)
    extent = span(projected)
    if extent <= 0:
        return None
    # At least ~1,000 samples across the viewport; coarsen only if a complex
    # coastline would exceed the small preview's rendering budget.
    for factor in (1, 1.5, 2, 3, 4, 6):
        tolerance = extent / 1_000 * factor
        tiny = extent / 1_400 * factor
        result = projected.simplify(tolerance, preserve_topology=True)
        kept = []
        for p in polygons(result):
            if span(p) < tiny and p.area < tiny * tiny:
                continue
            holes = [r.coords for r in p.interiors if span(Polygon(r)) >= tiny]
            kept.append(Polygon(p.exterior.coords, holes))
        if not kept:
            continue
        candidate = unary_union(kept)
        if (candidate.is_valid and candidate.geom_type in {"Polygon", "MultiPolygon"}
                and count_vertices(candidate) <= MAX_VERTICES
                and len(polygons(candidate)) <= MAX_COMPONENTS
                and abs(candidate.area / projected.area - 1) < 0.035):
            return scale(candidate, xfact=1/lon_scale, yfact=1, origin=(0, 0))
    return None

def rounded_geometry(geom):
    def rounded(value):
        if isinstance(value, (list, tuple)):
            return [rounded(x) for x in value]
        return round(value, 7)
    data = mapping(geom)
    data["coordinates"] = rounded(data["coordinates"])
    restored = shape(data)
    if not restored.is_valid or restored.is_empty:
        # The decimal rounding is only a size optimization; exact doubles
        # are safer than introducing a topology problem.
        data = mapping(geom)
    return data

def acceptable_source(iso, candidate, old):
    if candidate.is_empty or not candidate.is_valid:
        return False
    # Sentinel-2 land cover includes offshore rocks absent from the old
    # St Barthélemy sketch and the airport/reclaimed land missing from Gibraltar.
    if iso in {"BL", "GI"}:
        x0, y0, x1, y1 = candidate.bounds
        km2 = candidate.area * 111.2**2 * math.cos(math.radians(candidate.centroid.y))
        if iso == "BL":
            return -63.0 < x0 < x1 < -62.75 and 17.85 < y0 < y1 < 18.0 and 17 < km2 < 24
        return -5.38 < x0 < x1 < -5.33 and 36.10 < y0 < y1 < 36.16 and 5.5 < km2 < 7.5
    if iso == "VA":
        # The legacy Natural Earth point-like outline is much smaller than
        # the actual Vatican City. The vetted ADM0 source has a small extent
        # at the same location; allow that one intentional correction.
        return (span(candidate) < .025 and candidate.centroid.distance(old.centroid) < .02
                and candidate.area > old.area)
    return (.70 <= candidate.area / old.area <= 1.35
            and .70 <= span(candidate) / span(old) <= 1.30
            and candidate.centroid.distance(old.centroid) <= .12 * span(old))

def credits_html(credits):
    rows = []
    for item in credits:
        a = html.escape
        rows.append(f'<li><strong>{a(item["name"])}</strong> ({a(item["iso"])}): '
                    f'{a(item["source"])} ({a(item["year"])}), '
                    f'<a href="{a(item["license_url"])}">{a(item["license"])}</a>. '
                    f'<a href="{a(item["metadata_url"])}">Source metadata</a> · '
                    f'<a href="{a(item["geometry_url"])}">Original GeoJSON</a>.</li>')
    return """<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Map boundary credits · Travel Adventure Finder</title>
<style>body{font:16px/1.6 -apple-system,BlinkMacSystemFont,sans-serif;color:#302921;background:#fffaf0;max-width:740px;margin:3rem auto;padding:0 20px}a{color:#37513b}li{margin-bottom:12px}</style></head><body>
<h1>Map boundary credits</h1>
<p>Travel Adventure Finder uses Apple Maps for the basemap and generalized Natural Earth boundaries (public domain) for its world maps. Small country detail previews may also use <a href="https://www.geoboundaries.org/">geoBoundaries gbOpen</a> (Runfola et al., 2020, <a href="https://doi.org/10.1371/journal.pone.0231866">doi:10.1371/journal.pone.0231866</a>).</p>
<p>Australian island land boundaries: Australian Bureau of Statistics, ASGS Edition 3 (2021), © Commonwealth of Australia, <a href="https://www.abs.gov.au/website-privacy-copyright-and-disclaimer">CC BY 4.0</a>.</p>
<p>The following boundary data has been adapted by simplifying geometry for small offline map previews. Each source retains its original license; these illustrative outlines are not legal or navigation boundaries.</p>
<ul>
""" + "\n".join(rows) + """
</ul>
<p><a href="https://www.naturalearthdata.com/about/terms-of-use/">Natural Earth terms of use</a> · <a href="./">Travel Adventure Finder</a></p>
</body></html>
"""

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-cache", type=Path, required=True)
    parser.add_argument("--fetch", action="store_true", help="download pinned open source files")
    args = parser.parse_args()
    abs_path = args.source_cache / "ABS-ASGS2021-islands.geojson"
    if args.fetch:
        with urllib.request.urlopen(ABS_URL, timeout=45) as response:
            abs_path.write_bytes(response.read())
    if hashlib.sha256(abs_path.read_bytes()).hexdigest() != ABS_SHA256:
        raise ValueError("ABS island source checksum mismatch")
    abs_features = {f["properties"]["sa2_code_2021"]: f for f in load(abs_path)["features"]}
    seed = {s["iso2"]: s for s in load(SEEDS)}
    originals = natural_earth_features(FULL)
    simplified = natural_earth_features(SIMPLE)
    features, credits = [], []
    for iso in sorted(seed):
        if iso in EXCLUDED or iso in LEGACY_STABLE or iso not in originals or iso not in simplified:
            continue
        original = shape(originals[iso]["geometry"])
        simple = shape(simplified[iso]["geometry"])
        # Evaluate every country, not just small ones. Use precision for
        # compact countries, material distortion, or lost island coverage.
        if (original.is_empty or not original.is_valid or original.area <= 0 or
                count_vertices(original) <= count_vertices(simple)):
            continue
        if (span(original) > MAX_SPAN_DEGREES and iso not in ISLAND_GROUPS
                and not material_distortion(original, simple)):
            continue
        geom = original
        source = "Natural Earth"
        properties = {"ISO_A2": iso, "name": seed[iso]["name"], "source": source}
        if iso in ABS_NAMES:
            code, name = ABS_NAMES[iso]
            f = abs_features[code]
            assert f["properties"]["sa2_name_2021"] == name
            candidate = shape(f["geometry"])
            area = candidate.area * 111.2**2 * math.cos(math.radians(candidate.centroid.y))
            assert abs(area / f["properties"]["area_albers_sqkm"] - 1) < .08
            assert candidate.centroid.distance(original.centroid) < .2
            geom = screen_detail(candidate)
            assert geom is not None
            source = "Australian Bureau of Statistics"
            properties.update({"source": source, "source_id": code, "source_revision": "ASGS2021",
                               "source_sha256": ABS_SHA256})
            credits.append({"iso": iso, "name": seed[iso]["name"], "source": "Australian Bureau of Statistics (ABS), ASGS Edition 3, © Commonwealth of Australia",
                            "year": "2021", "license": "CC BY 4.0", "license_url": "https://creativecommons.org/licenses/by/4.0/",
                            "metadata_url": ABS_LICENSE, "geometry_url": ABS_URL})
        elif iso in HIGH_RES:
            code = HIGH_RES[iso]
            meta, meta_hash = cached_source(code, "-metaData.json", args.source_cache, args.fetch)
            raw, geo_hash = cached_source(code, ".geojson", args.source_cache, args.fetch)
            license_name = meta["boundaryLicense"]
            if license_name not in LICENSES or meta["boundaryISO"] != code or meta["boundaryType"] != "ADM0":
                raise ValueError(f"unexpected license or identity for {iso}: {license_name}")
            candidate = unary_union([p for f in raw["features"] for p in polygons(make_valid(shape(f["geometry"])))])
            if not acceptable_source(iso, candidate, original):
                raise ValueError(f"High resolution source differs unexpectedly for {iso}")
            detail = screen_detail(candidate)
            if detail is None:
                raise ValueError(f"Unable to simplify high resolution geometry safely for {iso}")
            geom = detail
            source = "geoBoundaries"
            properties.update({"source": source, "source_id": meta["boundaryID"],
                               "source_revision": REVISION, "source_sha256": geo_hash,
                               "metadata_sha256": meta_hash})
            credits.append({"iso": iso, "name": seed[iso]["name"], "source": meta["boundarySource"],
                            "year": meta.get("boundaryYear", ""), "license": license_name,
                            "license_url": LICENSES[license_name], "metadata_url": source_url(code, "-metaData.json"),
                            "geometry_url": source_url(code, ".geojson")})
        else:
            # Keep the source geometry unchanged when within budget. For
            # complex countries simplify individual landmasses in proportion
            # to the preview, not the world; preserve topology and area.
            if count_vertices(geom) > MAX_VERTICES or len(polygons(geom)) > MAX_COMPONENTS:
                if iso == "ID":
                    # Dense Indonesian archipelago: simplify each landmass
                    # independently and retain the largest 200. Whole-country
                    # simplification lost too many pieces for this scale.
                    parts = sorted(polygons(geom), key=lambda p: p.area, reverse=True)[:MAX_COMPONENTS]
                    for tolerance in (.02, .03, .04, .05):
                        candidate = unary_union([p.simplify(tolerance, preserve_topology=True) for p in parts])
                        if (candidate.is_valid and count_vertices(candidate) <= MAX_ISLAND_VERTICES
                                and geom.symmetric_difference(candidate).area / geom.area < .04):
                            geom = candidate
                            break
                    else:
                        continue
                elif iso in ISLAND_GROUPS and count_vertices(geom) <= MAX_ISLAND_VERTICES and len(polygons(geom)) <= MAX_COMPONENTS:
                    pass  # preserve widely scattered tiny but real islands
                elif geom.bounds[2] - geom.bounds[0] > 180:
                    continue  # do not simplify across the antimeridian
                else:
                    detail = screen_detail(geom)
                    if detail is None or (iso in ISLAND_GROUPS and len(polygons(detail)) < len(polygons(geom)) * .75):
                        continue
                    geom = detail
        if not geom.is_valid or count_vertices(geom) <= count_vertices(simple):
            continue
        # St Barthélemy's distant offshore rocks belong to it, but the
        # preview should fit the actual main island rather than mostly water.
        if iso == "BL":
            main_island = max(polygons(geom), key=lambda p: p.area)
            nearby = [part for part in polygons(geom) if part.distance(main_island) < .015]
            properties["preview_focus"] = list(unary_union(nearby).bounds)
        # For an archipelago whose previous map displayed just its main
        # community, keep the main-island zoom rather than replacing a useful
        # coastline preview with a nearly empty ocean. All component polygons
        # remain in the actual geometry, including distant islands.
        if (iso not in {"BQ", "AS", "FJ", "KI", "SH", "TF", "UM"} and
                len(polygons(geom)) > 1 and span(geom) > 8 * span(simple) and
                geom.area / ((geom.bounds[2]-geom.bounds[0]) * (geom.bounds[3]-geom.bounds[1])) < .01):
            anchor = max(polygons(simple), key=lambda p: p.area)
            nearby = [p for p in polygons(geom) if p.distance(anchor) <= max(.025, span(anchor) * 1.5)]
            if nearby:
                focus = unary_union(nearby)
                properties["preview_focus"] = [round(x, 7) for x in focus.bounds]
        features.append({"type": "Feature", "properties": properties, "geometry": rounded_geometry(geom)})
    assert (set(HIGH_RES) | set(ABS_NAMES)).issubset({c["iso"] for c in credits}), "High resolution candidates missing"
    OUTPUT.write_text(json.dumps({"type": "FeatureCollection", "features": features}, separators=(",", ":"), ensure_ascii=False) + "\n", encoding="utf-8")
    document = credits_html(credits)
    # Regenerating the base resource must not silently drop the independently
    # licensed supplemental data's attribution and download link.
    marker = "<!-- EXTRA BOUNDARIES START -->"
    if CREDITS.exists():
        existing = CREDITS.read_text(encoding="utf-8")
        if marker in existing:
            document = document.split("</body>", 1)[0] + marker + existing.split(marker, 1)[1]
    CREDITS.write_text(document, encoding="utf-8")
    print(f"{len(features)} higher-precision country previews ({len(credits)} higher-resolution attributed sources); {OUTPUT.stat().st_size:,} bytes")
    for f in features:
        iso = f["properties"]["ISO_A2"]
        print(f"{iso}: {count_vertices(shape(simplified[iso]['geometry']))} → {count_vertices(shape(f['geometry']))} vertices ({f['properties']['source']})")

if __name__ == "__main__":
    main()
