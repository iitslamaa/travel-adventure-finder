#!/usr/bin/env python3
"""Build a public, non-personal iOS bootstrap catalog from a successful /api/countries response.

Usage: python3 scripts/generate-ios-country-bootstrap.py /path/to/public-countries.json
Do not use a signed-in API response. Only country identity, seasonal patterns and
cost estimates are included; time-sensitive visa, advisory and personal scores
are deliberately excluded.
"""
import json
import math
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEST = ROOT / "apps/ios/TravelScoreriOS/App/Resources/country_bootstrap.json"
SEEDS = ROOT / "apps/web/data/seeds/countries.json"

def build(payload, seeds):
    by_iso = {c["iso2"]: c for c in payload}
    assert len(by_iso) == len(payload), "Duplicate country ISO"
    rows = []
    for seed in seeds:
        iso = seed["iso2"]
        source = by_iso[iso]
        facts = source["facts"]
        best = facts["fmSeasonalityBestMonths"]
        assert best and all(1 <= m <= 12 for m in best), iso
        affordability = facts["affordability"]
        assert isinstance(affordability, (int, float)) and math.isfinite(affordability) and 0 <= affordability <= 100, iso
        static_facts = {
            key: facts[key] for key in (
                "fmSeasonalityBestMonths", "fmSeasonalityShoulderMonths",
                "fmSeasonalityGoodMonths", "fmSeasonalityAvoidMonths",
                "fmSeasonalityNotes", "dailySpend", "affordabilityCategory",
                "affordability", "affordabilityBand",
            ) if key in facts
        }
        # Do not bundle the current month's score: Swift derives it from the
        # month arrays and the user's current selected month.
        # Prevent any extra private/provider metadata from entering the bundle.
        static_facts["dailySpend"] = {
            key: facts["dailySpend"][key] for key in (
                "totalUsd", "hotelUsd", "hostelUsd", "foodUsd", "activitiesUsd"
            ) if key in facts["dailySpend"]
        }
        rows.append({
            **{k: seed[k] for k in ("iso2", "name", "region", "subregion", "currency") if seed.get(k) is not None},
            "facts": static_facts,
        })
    assert len(rows) >= 240, "Incomplete bootstrap catalog"
    return sorted(rows, key=lambda row: row["iso2"])

if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit(__doc__)
    payload = json.loads(Path(sys.argv[1]).read_text())
    seeds = json.loads(SEEDS.read_text())
    rows = build(payload, seeds)
    DEST.write_text(json.dumps(rows, ensure_ascii=False, separators=(",", ":")) + "\n")
    print(f"Wrote {len(rows)} country records ({DEST.stat().st_size} bytes)")
