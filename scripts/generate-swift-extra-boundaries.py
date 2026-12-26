#!/usr/bin/env python3
"""Generate the small-country override sets from checked, independently licensed sources.

Requires shapely 2.1.2 and rasterio 1.4.4. Cache files are listed in
data/maps/extra-boundary-sources.json, including exact SHA-256 digests.
The ODbL derived database is intentionally separate from the original
Natural Earth / permissive country-detail resource.
"""
import argparse
import hashlib
import html
import importlib.util
import json
import math
from pathlib import Path

import numpy as np
import rasterio
from rasterio.features import shapes
from rasterio.windows import from_bounds
from shapely import make_valid
from shapely.geometry import box, shape
from shapely.ops import unary_union

ROOT = Path(__file__).resolve().parents[1]
RESOURCE = ROOT / "apps/ios/TravelScoreriOS/App/Resources"
MANIFEST = ROOT / "data/maps/extra-boundary-sources.json"
spec = importlib.util.spec_from_file_location("base", Path(__file__).with_name("generate-swift-detail-boundaries.py"))
base = importlib.util.module_from_spec(spec)
spec.loader.exec_module(base)
CC = {"GG":"GGY", "GP":"GLP", "JE":"JEY", "NU":"NIU", "TC":"TCA", "TK":"TKL"}
ODBL = {"BH":"BHR", "GD":"GRD", "KM":"COM", "LI":"LIE", "MC":"MCO",
        "NR":"NRU", "SG":"SGP", "SM":"SMR", "VC":"VCT", "WS":"WSM"}
OSM = {"BV":"13360562", "MF":"299354"}
RASTER = {"HM":("2177227",["S54E072"]), "MO":("1867188",["N21E111"]),
          "SX":("1231790",["N18W066","N15W066"]), "VI":("286898",["N18W066","N15W066"])}
# Broad geographic sanity envelopes (km², not legal area measurements).
AREA = {"BH":(700,900),"BV":(40,60),"GD":(320,400),"GG":(65,95),"GP":(1500,1800),
        "HM":(300,440),"JE":(105,140),"KM":(1500,1900),"LI":(145,175),
        "MC":(1.8,2.5),"MF":(45,60),"MO":(28,40),"NR":(19,25),"NU":(240,285),
        "SG":(680,800),"SM":(55,70),"SX":(28,40),"TC":(400,1000),"TK":(8,16),
        "VC":(340,430),"VI":(300,390),"WS":(2600,3100)}
ODBL_URL = "https://opendatacommons.org/licenses/odbl/1-0/"
ESA_URL = "https://esa-worldcover.org/en/data-access"
OSM_URL = "https://www.openstreetmap.org/copyright"
REV = base.REVISION
GEOSNAPSHOT = "1c423398df24ddf6e730b116567d2181c9782778d0459c3f3b76ca2f9f12b6bc"

def sha(p): return hashlib.sha256(p.read_bytes()).hexdigest()
def km2(g): return g.area * 111.2**2 * math.cos(math.radians(g.centroid.y))
def land(g): return unary_union(base.polygons(make_valid(g)))

def budget(code): return {"TC": 16000, "TK": 5000}.get(code, 4000)

def bounded(g, code):
    result = base.screen_detail(g)
    if result is not None and result.symmetric_difference(g).area/g.area < .04:
        return result
    # A widely dispersed atoll or ice-covered archipelago must be simplified
    # locally, not relative to the extent of the entire territory.
    parts = sorted(base.polygons(g), key=lambda p: p.area, reverse=True)[:200]
    for factor in (1,2,3,4,6,8,12,16,24,32):
        output = []
        for p in parts:
            extent = base.span(p)
            tolerance = max(.000035, extent / 1000) * factor
            simplified = p.simplify(tolerance, preserve_topology=True)
            for q in base.polygons(simplified):
                output.append(q)
        candidate = unary_union(output)
        if (candidate.is_valid and base.count_vertices(candidate) <= budget(code)
            and candidate.symmetric_difference(g).area / g.area < .05):
            return candidate
    raise ValueError(f"Cannot retain sufficient land for {code}")

def extract_land(admin, tiles, cache):
    result = []
    for tile in tiles:
        with rasterio.open(cache / (tile+".tif")) as ds:
            overlap = admin.intersection(box(*ds.bounds))
            if overlap.is_empty: continue
            win = from_bounds(*overlap.bounds, transform=ds.transform).round_offsets().round_lengths()
            values = ds.read(1, window=win)
            mask = (values != 80) & (values != 0) & (values != 255)
            for geom, _ in shapes(mask.astype("uint8"), mask=mask,
                                  transform=ds.window_transform(win), connectivity=4):
                p = shape(geom)
                if p.area < 1e-8: continue
                result.extend(base.polygons(make_valid(p).intersection(admin)))
    return unary_union(result)

def main():
    ap=argparse.ArgumentParser()
    ap.add_argument("--source-cache", type=Path, required=True)
    ap.add_argument("--record-source-lock", action="store_true",
                    help="Record new source checksums after manual source review")
    args=ap.parse_args()
    cache=args.source_cache
    original={f["properties"]["ISO_A2"]:f for f in json.loads((RESOURCE/"country_detail_boundaries.geo.json").read_text())["features"]}
    info={}
    def track(filename,url):
        p=cache/filename
        info[filename]={"sha256":sha(p),"url":url}
        return p
    lookup={}
    for f, ids in (("osm-lookup.json","R299354,R286898,R2425963,R2177227"),
                   ("osm-lookup2.json","R1231790,R1867188,R13360562,R1891583,R8449400")):
        url=f"https://nominatim.openstreetmap.org/lookup?osm_ids={ids}&format=jsonv2&polygon_geojson=1"
        for d in json.loads(track(f,url).read_text()):
            lookup[str(d["osm_id"])]=d
    sets={"extra":[],"odbl":[]}
    rows=[]
    for code in sorted(AREA):
        old=shape(original[code]["geometry"])
        props={"ISO_A2":code,"name":original[code]["properties"]["name"]}
        if code in CC or code in ODBL:
            iso=(CC|ODBL)[code]
            if code=="JE":
                url=f"https://www.geoboundaries.org/data/snapshots/{GEOSNAPSHOT}/gbOpen/JEY/ADM0/geoBoundaries-JEY-ADM0"
                revision=GEOSNAPSHOT
            else:
                url=base.source_url(iso,"")
                revision=REV
            meta_file=track(iso+".metadata.json",url+"-metaData.json")
            meta=json.loads(meta_file.read_text())
            file=track(iso+".geojson",url+".geojson")
            doc=json.loads(file.read_text())
            assert meta["boundaryISO"]==iso and meta["boundaryType"]=="ADM0"
            license=meta["boundaryLicense"]
            if code in CC:
                assert license in base.LICENSES, (code,license)
                dataset="extra"
                license_url=base.LICENSES[license]
                source="geoBoundaries"
            else:
                assert license=="Open Data Commons Open Database License 1.0", (code,license)
                dataset="odbl"
                license_url=ODBL_URL
                source="© OpenStreetMap · geoBoundaries" if "OpenStreetMap" in meta["boundarySource"] else "© URA · geoBoundaries"
            raw=unary_union([p for f in doc["features"] for p in base.polygons(make_valid(shape(f["geometry"])))])
            props.update(source=source,source_id=meta["boundaryID"],source_revision=revision,
                         source_sha256=sha(file),metadata_sha256=sha(meta_file),license=license)
            description=meta["boundarySource"]
            link=url+".geojson"
        else:
            rid=OSM[code] if code in OSM else RASTER[code][0]
            d=lookup[rid]
            assert d["osm_type"]=="relation" and str(d["osm_id"])==rid
            raw=land(shape(d["geojson"]))
            dataset="odbl"
            license="Open Data Commons Open Database License 1.0"
            license_url=ODBL_URL
            source="© OpenStreetMap"
            description="OpenStreetMap contributors"
            link=f"https://www.openstreetmap.org/relation/{rid}"
            if code in RASTER:
                tiles=RASTER[code][1]
                for tile in tiles:
                    track(tile+".tif",f"https://esa-worldcover.s3.amazonaws.com/v200/2021/map/ESA_WorldCover_10m_2021_v200_{tile}_Map.tif")
                raw=extract_land(raw,tiles,cache)
                source="© OpenStreetMap · ESA WorldCover"
                description+="; ESA WorldCover 2021 v200, CC BY 4.0 (land-only mask)"
                props["worldcover_tiles"]=tiles
            props.update(source=source,source_id=rid,source_revision="2026-12-25",
                         source_sha256=hashlib.sha256(json.dumps(d["geojson"],sort_keys=True).encode()).hexdigest(),license=license)
        g=bounded(raw,code)
        if code=="SX":
            # Same island, distinct catalog entries. Remove only incidental
            # sub-pixel overlap from independently sampled coastline data.
            mf=next(f for f in sets["odbl"] if f["properties"]["ISO_A2"]=="MF")
            overlap=g.intersection(shape(mf["geometry"]))
            assert overlap.area / g.area < .02, "Saint Martin boundary disagreement"
            g=land(g.difference(shape(mf["geometry"])))
        assert g.is_valid and not g.is_empty and AREA[code][0] <= km2(g) <= AREA[code][1], (code,km2(g))
        assert g.centroid.distance(old.centroid)<.35, code
        assert base.count_vertices(g)>base.count_vertices(old), code
        assert base.count_vertices(g)<=budget(code) and g.symmetric_difference(raw).area/raw.area<.05,code
        props["source_url"]=link
        sets[dataset].append({"type":"Feature","properties":props,"geometry":base.rounded_geometry(g)})
        rows.append((code,props["name"],description,license,license_url,link))
        print(f"{code}: {base.count_vertices(old)} → {base.count_vertices(g)} vertices; {len(base.polygons(g))} land parts; {km2(g):.2f} km²")
    assert set(AREA)=={f["properties"]["ISO_A2"] for features in sets.values() for f in features}
    if args.record_source_lock:
        MANIFEST.parent.mkdir(parents=True,exist_ok=True)
        MANIFEST.write_text(json.dumps(info,indent=2,sort_keys=True)+"\n")
    else:
        assert info==json.loads(MANIFEST.read_text()),"Source checksum mismatch"
    for key,features in sets.items():
        collection={"type":"FeatureCollection","features":features}
        if key=="odbl":
            collection["license"]="ODbL 1.0 — derived geographic database; © OpenStreetMap contributors, geoBoundaries source providers, ESA WorldCover 2021 (CC BY 4.0); see map-boundary-credits.html"
            collection["license_url"]=ODBL_URL
        (RESOURCE/f"country_detail_boundaries_{key}.geo.json").write_text(json.dumps(collection,separators=(",",":"),ensure_ascii=False)+"\n")
    # Keep the original credits intact and add a stable download link to the
    # exact derived database shipped with the app, not the app source code.
    credits=ROOT/"map-boundary-credits.html"
    body=credits.read_text().split("<!-- EXTRA BOUNDARIES START -->")[0]
    if "</body>" in body: body=body.split("</body>")[0]
    e=html.escape
    body+="<!-- EXTRA BOUNDARIES START -->\n<h2>Additional higher-detail outlines</h2>\n"
    body+=f'<p>© <a href="{OSM_URL}">OpenStreetMap contributors</a>. The separately bundled derived geographic database is offered under <a href="{ODBL_URL}">ODbL 1.0</a>: <a href="./apps/ios/TravelScoreriOS/App/Resources/country_detail_boundaries_odbl.geo.json" download>download the exact derived GeoJSON</a>. It does not include application code or other map databases. Land-masked entries also use <a href="{ESA_URL}">ESA WorldCover 2021 v200</a>, CC BY 4.0 (Zanaga et al., 2022, DOI: 10.5281/zenodo.7254221). Source checksums and URLs are provided in <a href="./data/maps/extra-boundary-sources.json">the source manifest</a>. These simplified boundaries are illustrative and not suitable for navigation or legal boundary determinations.</p>\n<ul>\n'
    body+="\n".join(f'<li><strong>{e(name)}</strong> ({code}): {e(desc)}. <a href="{e(lurl)}">{e(lic)}</a>. <a href="{e(link)}">Source geometry</a>.</li>' for code,name,desc,lic,lurl,link in rows)
    body+="\n</ul>\n</body></html>\n"
    credits.write_text(body)

if __name__=="__main__": main()
