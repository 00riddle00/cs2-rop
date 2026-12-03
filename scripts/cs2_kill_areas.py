"""
cs2_kill_areas.py — place every kill on the nav mesh (victim and attacker position).

Part 5 asks where kills and deaths happen and what they do to the round. The kill events
(data/processed/<match>/kills.parquet) carry exact attacker and victim positions at the
moment of the kill. This script assigns both positions to nav areas with the same
z-aware locator as cs2_nav_callouts.py (point-in-polygon, floor height resolution,
snapping of off-mesh points to the nearby area with the closest floor), and labels them
with the callout of that area from the nav_areas table cs2_nav_callouts.py already wrote.

Inputs   data/processed/**/kills.parquet, data/analysis/rounds.parquet,
         data/analysis/nav/<map>/nav_areas.parquet (+ nav_area_corners.parquet)
Output   data/analysis/nav/<map>/kill_areas.parquet: all kill columns, steam IDs as exact
         strings, plus for victim_ and attacker_: area_id, assigned_by, place,
         dist_to_<site>. kill_areas_version.txt records the output version.

Usage (from the project folder; without --map both maps are done):
    uv run --with scipy --with scikit-learn python scripts/cs2_kill_areas.py
    uv run --with scipy --with scikit-learn python scripts/cs2_kill_areas.py --map de_mirage
"""
from __future__ import annotations

import argparse
import glob
import sys
from pathlib import Path

import numpy as np
import pandas as pd

sys.path.insert(0, str(Path(__file__).resolve().parent))
from cs2_nav_callouts import AreaLocator, _id_to_str  # noqa: E402

KILL_AREAS_VERSION = "1"
SIDE = {"counter-terrorist": "CT", "ct": "CT", "terrorist": "T", "t": "T"}


def read_kills(pattern: str, match_ids: set[str]) -> pd.DataFrame:
    files = sorted(glob.glob(pattern, recursive=True))
    if not files:
        sys.exit(f"No files match {pattern!r}")
    frames = []
    for f in files:
        df = pd.read_parquet(f)
        for c in [c for c in df.columns if c.endswith("steamid")]:
            df[c] = _id_to_str(df[c])
        df["match_id"] = df["match_id"].astype(str)
        df = df[df["match_id"].isin(match_ids)]
        if len(df):
            frames.append(df)
    if not frames:
        sys.exit("No kills for this map")
    k = pd.concat(frames, ignore_index=True)
    for c in ("attacker_side", "victim_side", "assister_side"):
        if c in k.columns:
            k[c] = k[c].astype(str).str.lower().map(SIDE)
    return k


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--map", nargs="*", default=["de_dust2", "de_mirage"],
                    help="map(s) to process; default: de_dust2 de_mirage")
    ap.add_argument("--kills", default="data/processed/**/kills.parquet")
    ap.add_argument("--rounds", default="data/analysis/rounds.parquet")
    ap.add_argument("--nav-dir", default="data/analysis/nav")
    ap.add_argument("--snap-dist", type=float, default=64.0)
    args = ap.parse_args(argv)
    for map_name in args.map:
        run_map(map_name, args)


def run_map(map_name: str, args) -> None:
    args.map = map_name
    out = Path(args.nav_dir) / args.map
    areas_f, corners_f = out / "nav_areas.parquet", out / "nav_area_corners.parquet"
    if not areas_f.exists() or not corners_f.exists():
        sys.exit(f"{areas_f} not found: run cs2_nav_callouts.py (Part 3) for {args.map} first")

    print(f"[1/3] nav areas for {args.map}")
    areas = pd.read_parquet(areas_f)
    corners = pd.read_parquet(corners_f)
    geo_cols = ["area_id", "n_corners", "centroid_x", "centroid_y", "centroid_z", "size",
                "z_min", "z_max", "plane_a", "plane_b", "plane_c"]
    areas = areas.sort_values("area_id").reset_index(drop=True)
    loc = AreaLocator(corners, areas[geo_cols])
    label_cols = ["area_id", "place"] + [c for c in areas.columns if c.startswith("dist_to_")]

    print("[2/3] reading kills")
    rounds = pd.read_parquet(args.rounds)
    rounds = rounds[rounds["map"] == args.map]
    kills = read_kills(args.kills, set(rounds["match_id"].astype(str)))
    print(f"      {len(kills):,} kills in {kills.match_id.nunique()} matches")

    print("[3/3] assigning victim and attacker positions to nav areas")
    for who in ("victim", "attacker"):
        x, y, z = (kills[f"{who}_{c}"].to_numpy(dtype=float) for c in ("x", "y", "z"))
        ok = np.isfinite(x) & np.isfinite(y) & np.isfinite(z)
        res = pd.DataFrame({"area_id": np.full(len(kills), -1), "assigned_by": "none"})
        if ok.any():
            r = loc.locate(x[ok], y[ok], z[ok], snap_dist=args.snap_dist)
            res.loc[ok, "area_id"] = r["area_id"].to_numpy()
            res.loc[ok, "assigned_by"] = r["assigned_by"].to_numpy()
        lab = res.merge(areas[label_cols], on="area_id", how="left")
        lab.columns = [f"{who}_{c}" for c in lab.columns]
        kills = pd.concat([kills.reset_index(drop=True), lab.reset_index(drop=True)], axis=1)
        print(f"      {who}: " + kills[f"{who}_assigned_by"].value_counts(normalize=True).round(4)
              .to_string().replace("\n", f"\n      {who}: "))

    kills.to_parquet(out / "kill_areas.parquet", index=False)
    (out / "kill_areas_version.txt").write_text(KILL_AREAS_VERSION)
    print(f"done -> {out / 'kill_areas.parquet'}")


if __name__ == "__main__":
    main()
