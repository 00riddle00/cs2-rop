"""
cs2_nav_callouts.py — map CS2 player positions onto nav-mesh polygons and callouts.

What it does
------------
1.  Loads the map's navigation mesh with awpy (3.x ``awpy.NavMesh``; falls back to
    awpy 2.x ``awpy.nav.Nav``) and exports every nav area as a polygon
    (corners with x, y, z), plus the directed area-connection graph.
2.  Assigns every snapshot row (x, y, z) to a nav area. Point-in-polygon in XY,
    with stacked floors resolved by the area's height at that (x, y) — a plane
    fitted through the corners — so a player in a tunnel is not put on the bridge
    above. Points that fall just outside the mesh (edges, jumps) are snapped to
    the nearby area (within ``snap_dist`` units) whose floor height is closest; the
    same applies to points inside a polygon of another floor (e.g. a player in a lower
    passage just outside its polygon, below an upper-floor area).
3.  Labels nav areas with callouts. CS2 .nav files contain **no place names**;
    callouts come from the demo field ``last_place_name`` (m_szLastPlaceName).
    The callout of an area is the majority ``last_place_name`` of alive players
    observed in it. Areas never (or ambiguously) observed get the majority label
    of their labelled neighbours, propagated over the nav graph.
4.  Computes walking distances over the directed nav graph from every area to
    target callouts (default: the two bomb sites), so each player gets
    "path distance to A / B" rather than straight-line distance through walls.
5.  Optionally builds data-driven "zones": nav areas merged by
    connectivity-constrained Ward clustering (adjacent areas only).

Outputs (one folder per map, parquet unless noted)
-------
nav_area_corners   area_id, corner_idx, x, y, z            -> polygons for plotting in R
nav_edges          from_area, to_area, weight (directed)
nav_areas          area_id, centroid, size, place, label_source, zone, dist_to_<place>
snapshot_areas     the snapshot keys + area_id, assigned_by, dz, snap_dist,
                   place (from area), place_reported (from demo), dist_to_<place>
place_regions_template.csv   one row per callout with its centroid: the starting point for
                             place_regions.csv, the hand-made callout -> region mapping

Usage
-----
From the repo root (uv project; scipy and scikit-learn are added for this run only):

    uv run --with scipy --with scikit-learn python scripts/cs2_nav_callouts.py --map de_mirage --snapshots "data/processed/**/snapshots.parquet" --demo-dir demos --out data/analysis/nav --zones 25

Held-out games (test set), with the labels and distances of the training run:
    uv run --with scipy --with scikit-learn python scripts/cs2_nav_callouts.py --map de_mirage --snapshots "data/processed_test/**/snapshots.parquet" --out data/analysis/nav --areas-from data/analysis/nav/de_mirage/nav_areas.parquet --suffix _test

The snapshot files written by scripts/extract_awpy.py have x, y, z but no callout
column, so ``--demo-dir`` is needed: the script reads ``last_place_name`` from
demos/<match_id>.dem with awpy (demoparser2 as a fallback for awpy 2).
"""
from __future__ import annotations

import argparse
import glob
import sys
from pathlib import Path

import numpy as np
import pandas as pd
from scipy.sparse import csr_matrix
from scipy.sparse.csgraph import dijkstra
from scipy.spatial import cKDTree

NAV_OUTPUT_VERSION = "5"  # bump when outputs change; Part 3 rebuilds older outputs
PLACE_COLUMNS = ("place", "last_place_name", "player_last_place_name", "area_name", "place_reported")
XYZ_ALIASES = {"X": "x", "Y": "y", "Z": "z"}


# =============================================================================
# 1. Nav mesh loading (awpy 3.x, fallback 2.x)
# =============================================================================
def _xyz(c) -> tuple[float, float, float]:
    if isinstance(c, dict):
        return float(c.get("x", c.get("X"))), float(c.get("y", c.get("Y"))), float(c.get("z", c.get("Z")))
    if hasattr(c, "x"):
        return float(c.x), float(c.y), float(c.z)
    return float(c[0]), float(c[1]), float(c[2])


def _conn_id(c) -> int:
    if isinstance(c, (int, np.integer)):
        return int(c)
    if isinstance(c, dict):
        return int(c.get("area_id", c.get("id")))
    if hasattr(c, "area_id"):
        return int(c.area_id)
    return int(c)


def load_nav_mesh(map_name: str, nav_path: str | None = None):
    """Return (corners_df, edges_df, nav_object, awpy_major_version)."""
    try:
        from awpy import NavMesh  # awpy >= 3

        try:
            nav = NavMesh(nav_path or map_name)
        except Exception as e:
            sys.exit(f"awpy could not load the nav mesh for {map_name!r}: {e}\n"
                     "If the map data is not cached yet, see `awpy --help` for the download "
                     "command, or pass --nav-path to a .nav file.")
        id_col = next(c for c in ("area_id", "id") if c in nav.areas.columns)
        area_ids = [int(a) for a in nav.areas[id_col].to_list()]
        records = {a: nav.area(a) for a in area_ids}
        get_corners = lambda r: r["corners"]
        get_conns = lambda r: r["connections"]
        major = 3
    except ImportError:
        import awpy.data
        import awpy.nav  # awpy 2.x

        p = Path(nav_path) if nav_path else Path(awpy.data.NAVS_DIR) / f"{map_name}.json"
        nav = awpy.nav.Nav.from_json(p) if p.suffix == ".json" else awpy.nav.Nav.from_path(p)
        records = {int(k): v for k, v in nav.areas.items()}
        get_corners = lambda a: a.corners
        get_conns = lambda a: a.connections
        major = 2

    corner_rows, edge_rows = [], []
    for area_id, rec in records.items():
        for k, c in enumerate(get_corners(rec)):
            x, y, z = _xyz(c)
            corner_rows.append((area_id, k, x, y, z))
        for c in get_conns(rec):
            edge_rows.append((area_id, _conn_id(c)))
    corners = pd.DataFrame(corner_rows, columns=["area_id", "corner_idx", "x", "y", "z"])
    edges = pd.DataFrame(edge_rows, columns=["from_area", "to_area"]).drop_duplicates()
    edges = edges[edges.from_area != edges.to_area]
    edges = edges[edges.to_area.isin(records.keys())].reset_index(drop=True)
    return corners, edges, nav, major


def area_table(corners: pd.DataFrame) -> pd.DataFrame:
    """Per-area geometry: centroid, polygon size (shoelace), z range, height plane."""
    rows = []
    for area_id, g in corners.sort_values(["area_id", "corner_idx"]).groupby("area_id", sort=True):
        x, y, z = g.x.to_numpy(), g.y.to_numpy(), g.z.to_numpy()
        size = 0.5 * abs(np.dot(x, np.roll(y, -1)) - np.dot(y, np.roll(x, -1)))
        a, b, c = _fit_plane(x, y, z)
        rows.append(dict(area_id=area_id, n_corners=len(x), centroid_x=x.mean(), centroid_y=y.mean(),
                         centroid_z=z.mean(), size=size, z_min=z.min(), z_max=z.max(),
                         plane_a=a, plane_b=b, plane_c=c))
    return pd.DataFrame(rows)


def _fit_plane(x, y, z):
    """z ≈ a + b x + c y through the corners (falls back to mean z if degenerate)."""
    if len(x) >= 3:
        A = np.column_stack([np.ones_like(x), x, y])
        coef, *_ = np.linalg.lstsq(A, z, rcond=None)
        if np.all(np.isfinite(coef)) and np.linalg.matrix_rank(A) == 3:
            return tuple(float(v) for v in coef)
    return float(np.mean(z)), 0.0, 0.0


# =============================================================================
# 2. Point -> nav area assignment
# =============================================================================
def _points_in_polygon(px, py, vx, vy):
    """Even-odd ray casting, vectorised over points."""
    inside = np.zeros(px.shape, dtype=bool)
    j = len(vx) - 1
    with np.errstate(divide="ignore", invalid="ignore"):
        for i in range(len(vx)):
            crosses = (vy[i] > py) != (vy[j] > py)
            x_int = (vx[j] - vx[i]) * (py - vy[i]) / (vy[j] - vy[i]) + vx[i]
            inside ^= crosses & (px < x_int)
            j = i
    return inside


class AreaLocator:
    """Fast, z-aware point-in-nav-area lookup using a uniform XY grid index."""

    def __init__(self, corners: pd.DataFrame, areas: pd.DataFrame, cell: float = 128.0,
                 edge_step: float = 16.0):
        self.cell = cell
        self.areas = areas.set_index("area_id")
        self.ids = areas.area_id.to_numpy()
        self.planes = areas[["plane_a", "plane_b", "plane_c"]].to_numpy()
        g = corners.sort_values(["area_id", "corner_idx"]).groupby("area_id", sort=True)
        self.polys = [(gg.x.to_numpy(), gg.y.to_numpy(), gg.z.to_numpy()) for _, gg in g]
        assert len(self.polys) == len(self.ids)

        allx, ally = corners.x.to_numpy(), corners.y.to_numpy()
        self.x0, self.y0 = allx.min() - cell, ally.min() - cell
        self.ny = int(np.ceil((ally.max() - self.y0) / cell)) + 2
        self.grid: dict[int, list[int]] = {}
        for k, (vx, vy, _) in enumerate(self.polys):
            ix0, ix1 = self._ix(vx.min()), self._ix(vx.max())
            iy0, iy1 = self._iy(vy.min()), self._iy(vy.max())
            for ix in range(ix0, ix1 + 1):
                for iy in range(iy0, iy1 + 1):
                    self.grid.setdefault(ix * self.ny + iy, []).append(k)

        # Samples along polygon edges (+ centroids) for snapping off-mesh points.
        samples, owner = [], []
        for k, (vx, vy, vz) in enumerate(self.polys):
            n = len(vx)
            for i in range(n):
                j = (i + 1) % n
                L = np.hypot(vx[j] - vx[i], vy[j] - vy[i])
                t = np.linspace(0, 1, max(2, int(np.ceil(L / edge_step)) + 1))
                samples.append(np.column_stack([vx[i] + t * (vx[j] - vx[i]),
                                                vy[i] + t * (vy[j] - vy[i]),
                                                vz[i] + t * (vz[j] - vz[i])]))
                owner.append(np.full(len(t), k))
            samples.append(np.array([[vx.mean(), vy.mean(), vz.mean()]]))
            owner.append(np.array([k]))
        self.samples = np.vstack(samples)
        self.sample_owner = np.concatenate(owner)
        self.tree = cKDTree(self.samples[:, :2])

    def _ix(self, x):
        return np.floor((np.asarray(x) - self.x0) / self.cell).astype(np.int64)

    def _iy(self, y):
        return np.floor((np.asarray(y) - self.y0) / self.cell).astype(np.int64)

    def area_height(self, k, x, y):
        a, b, c = self.planes[k]
        return a + b * x + c * y

    def locate(self, x, y, z, z_below: float = 48.0, z_above: float = 96.0,
               snap_dist: float = 64.0, snap_z: float = 64.0, snap_k: int = 48) -> pd.DataFrame:
        """Return area_id, assigned_by, dz (player z - floor z) and snap_dist per point.

        assigned_by: 'inside'  — XY inside polygon and -z_below <= dz <= z_above
                     'snapped' — no polygon on the player's level contains the point;
                                 assigned to the nearby area (within snap_dist in XY)
                                 whose floor is closest in height (|dz| <= snap_z)
                     'inside_z_far' — inside a polygon in XY, but neither that floor nor
                                      any nearby area is within the height tolerance
                                      (closest floor kept; usually mid-air: jumps, drops)
                     'none'    — unassigned

        Points inside an upper-floor polygon but standing on the level below (for example
        in a passage just outside the lower area's polygon) are snapped to the lower level:
        among nearby areas the one with the closest floor height wins, not the nearest edge.
        """
        x, y, z = (np.asarray(v, dtype=float) for v in (x, y, z))
        n = len(x)
        best_k = np.full(n, -1)
        best_abs = np.full(n, np.inf)
        best_dz = np.full(n, np.nan)

        keys = self._ix(x) * self.ny + self._iy(y)
        order = np.argsort(keys, kind="stable")
        uniq, starts = np.unique(keys[order], return_index=True)
        ends = np.append(starts[1:], n)
        for key, s, e in zip(uniq, starts, ends):
            cand = self.grid.get(int(key))
            if not cand:
                continue
            idx = order[s:e]
            px, py, pz = x[idx], y[idx], z[idx]
            for k in cand:
                vx, vy, _ = self.polys[k]
                hit = _points_in_polygon(px, py, vx, vy)
                if not hit.any():
                    continue
                h = idx[hit]
                dz = pz[hit] - self.area_height(k, px[hit], py[hit])
                better = np.abs(dz) < best_abs[h]
                hb = h[better]
                best_k[hb] = k
                best_abs[hb] = np.abs(dz[better])
                best_dz[hb] = dz[better]

        inside = best_k >= 0
        z_ok = inside & (best_dz >= -z_below) & (best_dz <= z_above)
        assigned_by = np.where(z_ok, "inside", np.where(inside, "inside_z_far", "none")).astype(object)
        snap_d = np.where(inside, 0.0, np.nan)

        # Snap every point without a polygon on its own level: points outside all polygons
        # and points inside a polygon of another floor ('inside_z_far'). Candidates are the
        # areas owning the snap_k nearest edge samples within snap_dist (XY); the winner is
        # the candidate whose floor is closest in height, with XY distance as tie-breaker.
        todo = np.where(~z_ok)[0]
        if len(todo):
            kq = min(snap_k, len(self.samples))
            d, j = self.tree.query(np.column_stack([x[todo], y[todo]]), k=kq)
            d, j = np.atleast_2d(d), np.atleast_2d(j)
            owner = self.sample_owner[j]                                   # (m, kq)
            a, b, c = (self.planes[owner, i] for i in range(3))
            dz_c = z[todo, None] - (a + b * x[todo, None] + c * y[todo, None])
            ok = (d <= snap_dist) & (np.abs(dz_c) <= snap_z)
            score = np.where(ok, np.abs(dz_c) + 1e-3 * d, np.inf)
            pick = np.argmin(score, axis=1)
            rows = np.arange(len(todo))
            found = np.isfinite(score[rows, pick])
            # A snapped candidate replaces an 'inside_z_far' floor only if it is closer in height.
            better = found & (np.abs(dz_c[rows, pick]) < best_abs[todo])
            p = todo[better]
            best_k[p] = owner[rows, pick][better]
            best_dz[p] = dz_c[rows, pick][better]
            snap_d[p] = d[rows, pick][better]
            assigned_by[p] = "snapped"

        area_id = np.where(best_k >= 0, self.ids[np.clip(best_k, 0, None)], -1)
        return pd.DataFrame({"area_id": area_id, "assigned_by": assigned_by,
                             "dz": best_dz, "snap_dist": snap_d})


def validate_against_awpy(nav, major: int, x, y, z, ours, n: int = 2000, seed: int = 1) -> float | None:
    """Agreement of our assignment with awpy's own NavMesh.find_area (awpy 3 only)."""
    if major < 3 or not hasattr(nav, "find_area"):
        return None
    rng = np.random.default_rng(seed)
    idx = rng.choice(len(x), size=min(n, len(x)), replace=False)
    theirs = []
    for i in idx:
        a = nav.find_area((float(x[i]), float(y[i]), float(z[i])))
        theirs.append(-1 if a is None else int(a))
    theirs = np.array(theirs)
    mine = np.asarray(ours)[idx]
    both = theirs >= 0
    return float(np.mean(mine[both] == theirs[both])) if both.any() else None


# =============================================================================
# 3. Area -> callout labelling
# =============================================================================
def undirected_neighbours(edges: pd.DataFrame) -> dict[int, set[int]]:
    nb: dict[int, set[int]] = {}
    for a, b in zip(edges.from_area, edges.to_area):
        nb.setdefault(int(a), set()).add(int(b))
        nb.setdefault(int(b), set()).add(int(a))
    return nb


def label_areas(obs: pd.DataFrame, areas: pd.DataFrame, edges: pd.DataFrame,
                min_obs: int = 5, min_share: float = 0.5, max_iter: int = 200) -> pd.DataFrame:
    """obs: columns area_id, place (alive players, non-empty place)."""
    counts = obs.groupby(["area_id", "place"]).size().rename("n").reset_index()
    tot = counts.groupby("area_id").n.sum().rename("n_obs")
    top = counts.sort_values(["area_id", "n"], ascending=[True, False]).drop_duplicates("area_id")
    top = top.set_index("area_id").join(tot)
    top["share"] = top.n / top.n_obs

    out = areas[["area_id", "centroid_x", "centroid_y", "centroid_z"]].copy()
    out = out.join(top[["place", "n_obs", "share"]], on="area_id")
    ok = (out.n_obs >= min_obs) & (out.share >= min_share)
    out["label_source"] = np.where(ok, "observed", None)
    out.loc[~ok, "place"] = None
    out["n_obs"] = out.n_obs.fillna(0).astype(int)

    # Majority vote of labelled neighbours, repeated until stable.
    nb = undirected_neighbours(edges)
    label = {a: (None if pd.isna(p) else p) for a, p in zip(out.area_id, out.place)}
    cxyz = out.set_index("area_id")[["centroid_x", "centroid_y", "centroid_z"]]
    for _ in range(max_iter):
        changed = {}
        for a, lab in label.items():
            if lab is not None:
                continue
            labs = [(label[b], b) for b in nb.get(a, ()) if label.get(b) is not None]
            if not labs:
                continue
            vc = pd.Series([l for l, _ in labs]).value_counts()
            winners = vc[vc == vc.max()].index.tolist()
            if len(winners) > 1:  # tie: nearest labelled neighbour among the winners
                pa = cxyz.loc[a].to_numpy()
                cands = [(np.linalg.norm(cxyz.loc[b].to_numpy() - pa), l) for l, b in labs if l in winners]
                changed[a] = min(cands)[1]
            else:
                changed[a] = winners[0]
        if not changed:
            break
        label.update(changed)
    out["place"] = out.area_id.map(label)
    out.loc[out.label_source.isna() & out.place.notna(), "label_source"] = "propagated"
    out["place"] = out.place.fillna("Unlabelled")
    out["label_source"] = out.label_source.fillna("none")
    return out.drop(columns=["centroid_x", "centroid_y", "centroid_z"])


# =============================================================================
# 4. Walking distances over the nav graph
# =============================================================================
def nav_graph(areas: pd.DataFrame, edges: pd.DataFrame):
    pos = {a: i for i, a in enumerate(areas.area_id)}
    c = areas.set_index("area_id")[["centroid_x", "centroid_y", "centroid_z"]]
    e = edges[edges.from_area.isin(pos) & edges.to_area.isin(pos)]
    w = np.linalg.norm(c.loc[e.from_area].to_numpy() - c.loc[e.to_area].to_numpy(), axis=1)
    w = np.maximum(w, 1e-3)  # zero weights would be read as missing edges
    G = csr_matrix((w, (e.from_area.map(pos), e.to_area.map(pos))), shape=(len(pos), len(pos)))
    return G, pos, w


def distance_to_places(areas: pd.DataFrame, edges: pd.DataFrame, area_place: pd.Series,
                       targets: list[str]) -> pd.DataFrame:
    """Shortest walking distance from each area TO the nearest area of each target place.

    Connections are directional (drop-downs), so distances are computed on the
    reversed graph from the target areas.
    """
    G, pos, _ = nav_graph(areas, edges)
    out = pd.DataFrame({"area_id": areas.area_id})
    for t in targets:
        src = [pos[a] for a, p in area_place.items() if p == t and a in pos]
        col = f"dist_to_{t}"
        if not src:
            print(f"  ! no nav areas labelled '{t}' — {col} left empty", file=sys.stderr)
            out[col] = np.nan
            continue
        d = dijkstra(G.T.tocsr(), directed=True, indices=src, min_only=True)
        out[col] = np.where(np.isfinite(d), d, np.nan)
    return out


# =============================================================================
# 5. Data-driven zones (connectivity-constrained Ward clustering)
# =============================================================================
def make_zones(areas: pd.DataFrame, edges: pd.DataFrame, n_zones: int, z_weight: float = 2.0) -> pd.Series:
    from sklearn.cluster import AgglomerativeClustering

    G, pos, _ = nav_graph(areas, edges)
    A = ((G + G.T) > 0).astype(float)
    X = areas[["centroid_x", "centroid_y", "centroid_z"]].to_numpy() * np.array([1, 1, z_weight])
    lab = AgglomerativeClustering(n_clusters=n_zones, connectivity=A, linkage="ward").fit_predict(X)
    return pd.Series(lab, index=areas.area_id, name="zone")


# =============================================================================
# 6. Snapshot IO
# =============================================================================
def _id_to_str(s: pd.Series) -> pd.Series:
    """Exact string form of an integer ID column (no float rounding, no '.0')."""
    if pd.api.types.is_integer_dtype(s):
        return s.astype("int64" if pd.api.types.is_signed_integer_dtype(s) else "uint64").astype(str)
    if pd.api.types.is_float_dtype(s):  # already lossy upstream; best effort
        return s.map(lambda v: "" if pd.isna(v) else str(int(v)))
    return s.astype(str).str.replace(r"\.0$", "", regex=True)


def read_snapshots(pattern: str, map_name: str) -> pd.DataFrame:
    files = sorted(glob.glob(pattern, recursive=True))
    if not files:
        sys.exit(f"No files match {pattern!r}")
    short = map_name.replace("de_", "")
    frames = []
    for f in files:
        df = pd.read_parquet(f)
        df = df.rename(columns={k: v for k, v in XYZ_ALIASES.items() if k in df.columns})
        if "steamid" in df.columns:
            # Files differ in int64/uint64; concatenating them would turn steamid into
            # float64, which cannot hold 17-digit IDs exactly. Keep them as exact strings.
            df["steamid"] = _id_to_str(df["steamid"])
        if "map" in df.columns:
            df = df[df["map"] == map_name]
        elif "match_id" in df.columns:
            df = df[df["match_id"].astype(str).str.contains(short, regex=False)]
        if len(df):
            df["source_file"] = Path(f).name
            frames.append(df)
    if not frames:
        sys.exit(f"No rows for {map_name} in {len(files)} files")
    snaps = pd.concat(frames, ignore_index=True)
    need = {"match_id", "round_num", "tick", "x", "y", "z"}
    missing = need - set(snaps.columns)
    if missing:
        sys.exit(f"Snapshot files lack columns: {sorted(missing)}")
    return snaps


def _norm_cols(df: pd.DataFrame) -> pd.DataFrame:
    """Lower-case X/Y/Z and find the place column, whatever the parser called them."""
    ren = {c: c.lower() for c in df.columns if c in ("X", "Y", "Z")}
    df = df.rename(columns=ren)
    place_col = next((c for c in df.columns if "place" in c.lower()), None)
    if place_col is None:
        raise RuntimeError(f"no place column returned; columns: {list(df.columns)}")
    return df.rename(columns={place_col: "place"})


def _places_from_demo(dem: Path, ticks: list[int]) -> pd.DataFrame:
    """Player positions + demo callout (last_place_name) at the given ticks.

    Uses awpy >= 3 (Demo.ticks with raw/alias props); demoparser2 as a fallback.
    Positions are returned too, so callouts can be tied to nav areas without
    relying on player IDs (which differ in type between parsers/files).
    """
    try:
        from awpy import Demo

        demo = Demo(str(dem))
        # awpy 3 aliases do not include the callout, and an unknown name comes back as an
        # all-empty column rather than an error. So try the raw network field first and
        # accept a candidate only if it actually contains callouts.
        df, notes = None, []
        for prop in ("m_szLastPlaceName", "CCSPlayerPawn.m_szLastPlaceName", "last_place_name"):
            try:
                cand = demo.ticks(props=["X", "Y", "Z", "health", prop])
            except Exception as e:
                notes.append(f"{prop}: error {e}")
                continue
            if hasattr(cand, "to_pandas"):
                cand = cand.to_pandas()
            pc = next((c for c in cand.columns if "place" in c.lower()), None)
            filled = 0.0 if pc is None else float((cand[pc].notna() & (cand[pc].astype(str) != "")).mean())
            notes.append(f"{prop}: column {pc!r}, {filled:.1%} filled")
            if filled > 0:
                df = cand
                break
        if df is None:
            raise RuntimeError("no callout field with values. Tried -> " + "; ".join(notes))
        print(f"        callout field used: {notes[-1]}")
    except ImportError:
        from demoparser2 import DemoParser

        df = pd.DataFrame(DemoParser(str(dem)).parse_ticks(
            ["X", "Y", "Z", "health", "last_place_name"], ticks=ticks))
    df = _norm_cols(df)
    missing = {"tick", "x", "y", "z"} - set(df.columns)
    if missing:
        raise RuntimeError(f"missing columns {sorted(missing)}; got {list(df.columns)}")
    df["tick"] = df["tick"].astype("int64")
    keep = ["tick", "x", "y", "z", "place"] + (["health"] if "health" in df.columns else [])
    return df.loc[df["tick"].isin(set(ticks)), keep]


def place_observations(snaps: pd.DataFrame, demo_dir: str) -> pd.DataFrame | None:
    """Positions + demo callouts at the snapshot ticks of every match that has a demo."""
    parts, first_error = [], None
    matches = sorted(snaps["match_id"].unique())
    for k, mid in enumerate(matches, 1):
        dem = Path(demo_dir) / f"{mid}.dem"
        if not dem.exists():
            print(f"  ! [{k}/{len(matches)}] no demo {dem.name}: skipped for callout labels",
                  file=sys.stderr)
            continue
        ticks = sorted(int(t) for t in snaps.loc[snaps.match_id == mid, "tick"].unique())
        try:
            df = _places_from_demo(dem, ticks)
        except Exception as e:
            first_error = first_error or f"{dem.name}: {e}"
            print(f"  ! [{k}/{len(matches)}] {dem.name}: could not read places ({e})", file=sys.stderr)
            continue
        df["match_id"] = mid
        parts.append(df)
        n_named = int((df["place"].notna() & (df["place"].astype(str) != "")).sum())
        print(f"      [{k}/{len(matches)}] {mid}: {len(df):,} player-ticks, {n_named:,} with a callout")
    if not parts:
        sys.exit(f"No callouts could be read from any demo, so nav areas cannot be labelled.\n"
                 f"First error: {first_error}")
    obs = pd.concat(parts, ignore_index=True)
    named = obs["place"].notna() & (obs["place"].astype(str) != "")
    top = obs.loc[named, "place"].value_counts().head(12)
    print(f"      {named.sum():,} observations with a callout; {obs.loc[named, 'place'].nunique()} distinct callouts")
    print("      most frequent: " + ", ".join(f"{p} ({n})" for p, n in top.items()))
    return obs


def attach_reported_places(snaps: pd.DataFrame, obs: pd.DataFrame) -> pd.DataFrame:
    """Demo callout per snapshot row, matched on (match, tick, rounded x/y position).

    Only used for the agreement check in the R notebook; area labels come from `obs`.
    """
    key = lambda d: pd.DataFrame({
        "match_id": d["match_id"].to_numpy(),
        "_tick": d["tick"].astype("int64").to_numpy(),
        "_x": np.round(d["x"].to_numpy(dtype=float)).astype("int64"),
        "_y": np.round(d["y"].to_numpy(dtype=float)).astype("int64"),
    })
    lk = key(obs).assign(place_reported=obs["place"].to_numpy())
    lk = lk.drop_duplicates(["match_id", "_tick", "_x", "_y"])
    k = key(snaps)
    merged = k.merge(lk, on=["match_id", "_tick", "_x", "_y"], how="left")
    out = snaps.reset_index(drop=True).copy()
    out["place_reported"] = merged["place_reported"].to_numpy()
    print(f"      demo callout matched to {out['place_reported'].notna().mean():.1%} of snapshot rows "
          f"(by tick + position)")
    return out


def find_place_column(df: pd.DataFrame) -> str | None:
    for c in PLACE_COLUMNS:
        if c in df.columns:
            return c
    return None


# =============================================================================
# main
# =============================================================================
def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--map", required=True, help="e.g. de_mirage")
    ap.add_argument("--snapshots", required=True, help="glob, e.g. 'data/processed/**/*snapshots.parquet'")
    ap.add_argument("--out", required=True, help="output folder (a sub-folder per map is created)")
    ap.add_argument("--nav-path", default=None, help="explicit .nav (awpy 3) or .json (awpy 2) file")
    ap.add_argument("--demo-dir", default=None, help="folder with <match_id>.dem, if snapshots lack place names")
    ap.add_argument("--targets", nargs="*", default=["BombsiteA", "BombsiteB"],
                    help="callouts to compute walking distances to")
    ap.add_argument("--zones", type=int, default=0, help="number of data-driven zones (0 = skip)")
    ap.add_argument("--min-obs", type=int, default=5)
    ap.add_argument("--min-share", type=float, default=0.5)
    ap.add_argument("--snap-dist", type=float, default=64.0)
    ap.add_argument("--areas-from", default=None,
                    help="nav_areas.parquet of an earlier run (the training games): reuse its callout "
                         "labels and walking distances, only assign the new snapshots to areas, and "
                         "write snapshot_areas<suffix>.parquet without touching the other outputs")
    ap.add_argument("--suffix", default="", help="file-name suffix for --areas-from, e.g. _test")
    args = ap.parse_args(argv)

    out = Path(args.out) / args.map
    out.mkdir(parents=True, exist_ok=True)

    print(f"[1/5] nav mesh for {args.map}")
    corners, edges, nav, major = load_nav_mesh(args.map, args.nav_path)
    areas = area_table(corners)
    print(f"      {len(areas)} areas, {len(edges)} directed connections (awpy {major}.x)")

    print("[2/5] reading snapshots")
    snaps = read_snapshots(args.snapshots, args.map)
    place_obs = None
    if find_place_column(snaps) is None and args.demo_dir:
        print("      reading callouts (last_place_name) from the demos")
        place_obs = place_observations(snaps, args.demo_dir)
        if place_obs is not None:
            snaps = attach_reported_places(snaps, place_obs)
    place_col = find_place_column(snaps)
    if place_col is not None:  # keep the demo's own label apart from the area label added later
        snaps = snaps.rename(columns={place_col: "place_reported"})
        place_col = "place_reported"
    alive = (snaps["health"] > 0) if "health" in snaps.columns else pd.Series(True, index=snaps.index)
    print(f"      {len(snaps):,} rows; place column: {place_col or 'NONE'}")

    print("[3/5] assigning points to nav areas")
    loc = AreaLocator(corners, areas)
    assign = loc.locate(snaps.x.to_numpy(), snaps.y.to_numpy(), snaps.z.to_numpy(), snap_dist=args.snap_dist)
    snaps = pd.concat([snaps.reset_index(drop=True), assign], axis=1)
    print("      " + snaps.assigned_by.value_counts(normalize=True).round(4).to_string().replace("\n", "\n      "))
    agree = validate_against_awpy(nav, major, snaps.x.to_numpy(), snaps.y.to_numpy(), snaps.z.to_numpy(),
                                  snaps.area_id.to_numpy())
    if agree is not None:
        print(f"      agreement with awpy NavMesh.find_area on a sample: {agree:.3f}")

    if args.areas_from:
        # Held-out games: callouts and distances come from the training run, so nothing about the
        # areas is learnt from these games; only their positions are placed on the mesh.
        trained = pd.read_parquet(args.areas_from)
        if not set(trained.area_id).issuperset(set(areas.area_id)):
            sys.exit("--areas-from does not match this nav mesh (different area ids)")
        keep_area_cols = ["area_id", "place"] + (["zone"] if "zone" in trained else []) + \
                         [c for c in trained.columns if c.startswith("dist_to_")]
        snaps = snaps.merge(trained[keep_area_cols], on="area_id", how="left")
        target = out / f"snapshot_areas{args.suffix}.parquet"
        if not args.suffix:
            sys.exit("--areas-from needs a --suffix so that the training snapshot_areas.parquet is kept")
        snaps.to_parquet(target, index=False)
        print(f"[4/5] labels and distances from {args.areas_from}; done -> {target}")
        return

    print("[4/5] labelling areas with callouts")
    if place_obs is not None:
        # Callouts observed in the demos, placed on the nav mesh by their own positions.
        o = place_obs.reset_index(drop=True)
        oa = loc.locate(o.x.to_numpy(), o.y.to_numpy(), o.z.to_numpy(), snap_dist=args.snap_dist)
        o_alive = (o["health"] > 0).to_numpy() if "health" in o.columns else np.ones(len(o), bool)
        obs = pd.DataFrame({"area_id": oa["area_id"].to_numpy(), "place": o["place"].to_numpy()})
        obs = obs[o_alive & (obs.area_id >= 0).to_numpy() & obs.place.notna().to_numpy()
                  & (obs.place.astype(str) != "").to_numpy()]
        print(f"      {len(obs):,} alive, on-mesh callout observations")
        labels = label_areas(obs, areas, edges, args.min_obs, args.min_share)
        print("      " + labels.label_source.value_counts().to_string().replace("\n", "\n      "))
    elif place_col is not None:
        obs = snaps.loc[alive.to_numpy() & (snaps.area_id >= 0), ["area_id", place_col]]
        obs = obs.rename(columns={place_col: "place"})
        obs = obs[obs.place.notna() & (obs.place.astype(str) != "")]
        labels = label_areas(obs, areas, edges, args.min_obs, args.min_share)
        print("      " + labels.label_source.value_counts().to_string().replace("\n", "\n      "))
    else:
        print("      no place names available: areas stay 'Unlabelled' (use --demo-dir or --zones)")
        labels = areas[["area_id"]].assign(place="Unlabelled", n_obs=0, share=np.nan, label_source="none")
    areas = areas.merge(labels, on="area_id", how="left")

    if args.zones > 0:
        areas = areas.merge(make_zones(areas, edges, args.zones).reset_index(), on="area_id", how="left")

    print("[5/5] walking distances")
    dist = distance_to_places(areas, edges, areas.set_index("area_id").place, args.targets)
    areas = areas.merge(dist, on="area_id", how="left")

    keep_area_cols = ["area_id", "place"] + (["zone"] if "zone" in areas else []) + \
                     [c for c in areas.columns if c.startswith("dist_to_")]
    snaps = snaps.merge(areas[keep_area_cols], on="area_id", how="left")
    G, pos, w = nav_graph(areas, edges)
    edges_out = edges[edges.from_area.isin(pos) & edges.to_area.isin(pos)].assign(weight=w)

    corners.to_parquet(out / "nav_area_corners.parquet", index=False)
    edges_out.to_parquet(out / "nav_edges.parquet", index=False)
    areas.to_parquet(out / "nav_areas.parquet", index=False)
    snaps.to_parquet(out / "snapshot_areas.parquet", index=False)
    tmpl = (areas.groupby("place").agg(n_areas=("area_id", "size"), total_size=("size", "sum"),
                                       centroid_x=("centroid_x", "mean"), centroid_y=("centroid_y", "mean"))
            .reset_index().assign(region=""))
    tmpl.to_csv(out / "place_regions_template.csv", index=False)
    (out / "nav_version.txt").write_text(NAV_OUTPUT_VERSION)
    print(f"done -> {out}")


if __name__ == "__main__":
    main()
