"""Map control at the Part 3 snapshot times, from the demos (awpy 3 ``map_control``).

For every round of one map, the script picks the same snapshot that Part 3 uses for
each prediction time t: the latest ``snapshots.parquet`` tick with
``freeze_end_tick <= tick`` and ``(tick - freeze_end_tick) / tick_rate <= t``.
At those ticks it runs awpy's map-control model and writes, per method:

* ``map_control.parquet``: match_id, round_num, snapshot_s, tick, method, ct, t,
  contested, neutral, net_control (size-weighted fractions of the whole nav mesh;
  net_control = ct - t);
* ``map_control_places.parquet``: the same per callout, as areas: size, ct_size,
  t_size (an area counts for a side when that side holds it alone or contested).
  Part 3 sums these into regions with ``place_regions.csv``.

Methods: ``reachability`` (who reaches each nav area first over the nav graph; fires
block paths; needs only the nav mesh) and ``vision`` (line of sight within a 90 degree
field of view; smokes block rays; needs awpy's collision mesh, downloaded once to
~/.awpy). If the vision mesh cannot be loaded (e.g. offline, not cached), vision is
skipped with a warning and reachability is still written.

Run once per map from the project folder, after cs2_nav_callouts.py::

    uv run python scripts/cs2_map_control.py --map de_mirage

Held-out games (test set): same times as Part 3, test inputs, outputs with a suffix::

    uv run python scripts/cs2_map_control.py --map de_mirage --snapshots "data/processed_test/**/snapshots.parquet" --rounds data/analysis_test/rounds_test.parquet --demo-dir demos/testdemos --suffix _test --times 0 15 30 35 40 45 50 55 60 65 70 75 80 85 90 95 100 105 110 115

Matches recorded in several parts (a ``part`` column with more than one value) are
skipped: their ticks are local to each part and would need the matching demo file.
"""
from __future__ import annotations

import argparse
import glob
import os
import sys
import time
from pathlib import Path

import numpy as np
import pandas as pd
import polars as pl

MC_OUTPUT_VERSION = "1"  # bump when outputs change; Part 3 rebuilds older outputs


def read_targets(snap_glob: str, rounds_file: str, map_name: str, times: list[float],
                 tick_rate: float) -> pd.DataFrame:
    """One row per (match, round, t): the tick Part 3 uses as the snapshot at time t."""
    rounds = pd.read_parquet(rounds_file)
    rounds = rounds[rounds["map"] == map_name]
    keep = ["match_id", "round_num", "freeze_end_tick"] + (["part"] if "part" in rounds else [])
    rounds = rounds[keep].dropna(subset=["freeze_end_tick"])

    files = sorted(glob.glob(snap_glob, recursive=True))
    if not files:
        sys.exit(f"No files match {snap_glob!r}")
    frames = []
    for f in files:
        df = pd.read_parquet(f)
        if "map" in df.columns:
            df = df[df["map"] == map_name]
        else:
            df = df[df["match_id"].astype(str).isin(set(rounds["match_id"].astype(str)))]
        if not len(df):
            continue
        cols = ["match_id", "round_num", "tick"] + (["part"] if "part" in df.columns else [])
        frames.append(df[cols].drop_duplicates())
    if not frames:
        sys.exit(f"No snapshot rows for {map_name}")
    ticks = pd.concat(frames, ignore_index=True)

    multipart = set()
    if "part" in ticks.columns:
        n_parts = ticks.groupby("match_id")["part"].nunique()
        multipart = set(n_parts[n_parts > 1].index)
        ticks = ticks.drop(columns="part")
    rounds = rounds.drop(columns=[c for c in ["part"] if c in rounds.columns]).drop_duplicates(
        ["match_id", "round_num"])

    ticks = ticks.merge(rounds, on=["match_id", "round_num"], how="inner")
    ticks = ticks[ticks["tick"] >= ticks["freeze_end_tick"]]   # freeze-end snapshot = round start (t = 0)
    ticks["seconds"] = (ticks["tick"] - ticks["freeze_end_tick"]) / tick_rate

    out = []
    for t in times:
        d = ticks[ticks["seconds"] <= t]
        d = d.loc[d.groupby(["match_id", "round_num"])["tick"].idxmax()]
        out.append(d.assign(snapshot_s=float(t))[["match_id", "round_num", "snapshot_s", "tick", "seconds"]])
    targets = pd.concat(out, ignore_index=True)
    targets["tick"] = targets["tick"].astype("int64")
    if multipart:
        print(f"      skipping multipart match(es): {', '.join(sorted(multipart))}", file=sys.stderr)
        targets = targets[~targets["match_id"].isin(multipart)]
    return targets


def _load_engine(map_name: str, methods: list[str]):
    """awpy's nav mesh / visibility checker and its per-tick map-control routine."""
    from awpy import map_control as mc

    nav = mc._nav(map_name, None)
    vis = None
    if any(m in mc.LINE_OF_SIGHT_METHODS for m in methods):
        try:
            vis = mc._visibility(map_name, None)
        except Exception as e:  # mesh not cached and no network, etc.
            print(f"  ! vision mesh for {map_name} could not be loaded ({e}); "
                  f"line-of-sight methods skipped", file=sys.stderr)
            methods = [m for m in methods if m not in mc.LINE_OF_SIGHT_METHODS]
    return mc, nav, vis, methods


def run_match(dem: Path, ticks: list[int], methods: list[str], mc, nav, vis,
              area_place: pd.DataFrame) -> tuple[list[dict], list[pd.DataFrame]]:
    from awpy import Demo

    demo = Demo(str(dem))
    snaps = demo.snapshots(ticks=ticks)
    params = mc.MapControlParams()
    summaries, places = [], []
    for method in methods:
        smokes, fires = mc._occluders(demo, method)
        for (tick,), group in snaps.sort("tick").group_by(["tick"], maintain_order=True):
            res = mc._compute_at(int(tick), group, method=method, nav=nav, vis=vis,
                                 smokes=smokes, fires=fires, params=params, detail=True)
            summaries.append({"tick": int(tick), "method": method,
                              "ct": res["ct_fraction"], "t": res["t_fraction"],
                              "contested": res["contested_fraction"],
                              "neutral": res["neutral_fraction"],
                              "net_control": res["net_control"]})
            a = pd.DataFrame({"area_id": np.asarray(res["area_ids"], dtype="int64"),
                              "ct": np.asarray(res["ct"], dtype=bool),
                              "t": np.asarray(res["t"], dtype=bool)})
            a = a.merge(area_place, on="area_id", how="inner")
            g = (a.assign(ct_size=a["size"] * a["ct"], t_size=a["size"] * a["t"])
                  .groupby("place", as_index=False)[["size", "ct_size", "t_size"]].sum())
            places.append(g.assign(tick=int(tick), method=method))
    return summaries, places


def _safe_write(df: pd.DataFrame, path: Path, tries: int = 10, wait: float = 1.0) -> None:
    """Write to a temporary file, then swap it in, retrying while another program holds the file.

    On Windows a parquet file that is open (memory-mapped) in R or another program cannot be
    overwritten (WinError 1224/32). The finished results are kept in <name>.new.parquet if the
    swap keeps failing, so the computation is not lost.
    """
    tmp = path.with_name(path.stem + ".new.parquet")
    df.to_parquet(tmp, index=False)
    for i in range(tries):
        try:
            os.replace(tmp, path)
            return
        except OSError as e:
            last = e
            time.sleep(wait)
    sys.exit(f"Could not replace {path}: another program has it open ({last}).\n"
             f"The new results are saved in {tmp}. Close R/RStudio sessions or viewers that have "
             f"{path.name} open, then rename {tmp.name} to {path.name} (or run the script again).")


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--map", required=True, help="e.g. de_mirage")
    ap.add_argument("--snapshots", default="data/processed/**/snapshots.parquet")
    ap.add_argument("--rounds", default="data/analysis/rounds.parquet")
    ap.add_argument("--demo-dir", default="demos")
    ap.add_argument("--nav-out", default="data/analysis/nav",
                    help="folder of cs2_nav_callouts.py outputs (per-map sub-folder); outputs go there too")
    ap.add_argument("--times", nargs="+", type=float, default=[0, 15, 30, 45, 60, 75, 90, 105, 115])
    ap.add_argument("--methods", nargs="+", default=["reachability", "vision"],
                    choices=["reachability", "vision", "raycast"])
    ap.add_argument("--tick-rate", type=float, default=64.0)
    ap.add_argument("--suffix", default="",
                    help="output file-name suffix, e.g. _test for the held-out games (the area labels "
                         "are still read from nav_areas.parquet of the training run)")
    args = ap.parse_args(argv)

    out = Path(args.nav_out) / args.map
    areas_file = out / "nav_areas.parquet"
    if not areas_file.exists():
        sys.exit(f"{areas_file} not found: run scripts/cs2_nav_callouts.py for {args.map} first")
    area_place = pd.read_parquet(areas_file, columns=["area_id", "place", "size"])
    area_place["area_id"] = area_place["area_id"].astype("int64")

    print(f"[1/3] snapshot ticks at t = {args.times} s")
    targets = read_targets(args.snapshots, args.rounds, args.map, args.times, args.tick_rate)
    print(f"      {len(targets):,} (round, t) targets in {targets.match_id.nunique()} matches, "
          f"{targets[['match_id', 'tick']].drop_duplicates().shape[0]:,} distinct ticks")

    print(f"[2/3] awpy map control: {', '.join(args.methods)}")
    mc, nav, vis, methods = _load_engine(args.map, args.methods)
    if not methods:
        sys.exit("no map-control method left to run")
    nav_ids = set(int(i) for i in nav.areas["area_id"].to_list())
    overlap = len(nav_ids & set(area_place.area_id)) / max(len(nav_ids), 1)
    if overlap < 0.95:
        print(f"  ! only {overlap:.1%} of awpy nav areas are in nav_areas.parquet; "
              f"rebuild with cs2_nav_callouts.py", file=sys.stderr)

    summaries, places, failed = [], [], []
    matches = sorted(targets["match_id"].unique())
    for k, mid in enumerate(matches, 1):
        dem = Path(args.demo_dir) / f"{mid}.dem"
        if not dem.exists():
            print(f"  ! [{k}/{len(matches)}] no demo {dem.name}: skipped", file=sys.stderr)
            failed.append(mid)
            continue
        ticks = sorted(set(int(t) for t in targets.loc[targets.match_id == mid, "tick"]))
        t0 = time.time()
        try:
            s, p = run_match(dem, ticks, methods, mc, nav, vis, area_place)
        except Exception as e:
            print(f"  ! [{k}/{len(matches)}] {dem.name}: {type(e).__name__}: {e}", file=sys.stderr)
            failed.append(mid)
            continue
        summaries += [dict(r, match_id=mid) for r in s]
        places += [d.assign(match_id=mid) for d in p]
        print(f"      [{k}/{len(matches)}] {mid}: {len(ticks)} ticks x {len(methods)} method(s) "
              f"in {time.time() - t0:.0f} s")
    if not summaries:
        sys.exit("map control could not be computed for any match")

    print("[3/3] writing")
    keys = targets[["match_id", "round_num", "snapshot_s", "tick"]]
    summ = keys.merge(pd.DataFrame(summaries), on=["match_id", "tick"], how="inner")
    plc = keys.merge(pd.concat(places, ignore_index=True), on=["match_id", "tick"], how="inner")
    _safe_write(summ, out / f"map_control{args.suffix}.parquet")
    _safe_write(plc, out / f"map_control_places{args.suffix}.parquet")
    (out / f"map_control_version{args.suffix}.txt").write_text(MC_OUTPUT_VERSION + "\n" + " ".join(methods))
    print(summ.groupby(["method", "snapshot_s"])[["ct", "t", "contested", "net_control"]]
              .mean().round(3).to_string())
    if failed:
        print(f"      no map control for: {', '.join(failed)}")
    print(f"done -> {out}")


if __name__ == "__main__":
    main()
