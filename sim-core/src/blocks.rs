//! Block-face computation: planar road graph -> bounded faces minus road strokes.
//!
//! Pipeline (see `docs/agent-control.md` §"Block faces"):
//! 1. Discretise each road centreline (arc: uniform angular step so the chord
//!    sagitta is <= 0.05 m; polyline: as given, zero-length segments dropped).
//! 2. Split all centreline segments at pairwise intersections (proper crossings,
//!    T-junctions, collinear overlaps at existing endpoints), snap vertices to
//!    1e-6 m and dedupe into an undirected planar graph.
//! 3. Trace half-edge loops (next = predecessor in CCW order at the arrival
//!    node, so bounded faces come out CCW) and keep the loops with positive
//!    shoelace area.
//! 4. Build each road's stroke as the union of per-segment rectangles (square
//!    caps at the two open ends: extended by half a width) plus mitred join
//!    wedges (miter limit 4, bevel fallback); clean the union with `i_overlay`.
//! 5. For every bounded face: `difference(face, union(strokes))` with
//!    `i_overlay` (i64 integer engine); quantise output vertices to mm
//!    (`round3`), drop duplicate/collinear vertices, require simple rings.
//!    Outer rings are emitted CCW, holes CW, both open (first point not
//!    repeated). Every resulting shape is one block. Blocks are sorted by
//!    centroid (x, z) rounded to mm, tie-broken by area then canonical ring,
//!    and numbered `b1`, `b2`, ...

use std::collections::{BTreeMap, HashSet};
use std::panic::{catch_unwind, AssertUnwindSafe};

use i_overlay::core::fill_rule::FillRule;
use i_overlay::core::overlay_rule::OverlayRule;
use i_overlay::float::overlay::FloatOverlay;
use serde_json::{Map, Number, Value};

type Pt = [f64; 2];
type Contour = Vec<Pt>;
type Shape = Vec<Contour>;
type Key = (i64, i64);

/// Graph vertex quantisation: 1e-6 m.
const SNAP: f64 = 1_000_000.0;
/// Endpoint-on-segment / near-coincident endpoint tolerance (metres).
const ON_TOL: f64 = 2.0e-6;
/// Collinear simplification tolerance (perpendicular distance, metres).
const COLLINEAR_TOL: f64 = 1.0e-9;
/// Rings and blocks with area <= this are discarded (m^2).
const TINY_AREA: f64 = 1.0e-6;
/// Maximum miter length as a multiple of the half-width.
const MITER_LIMIT: f64 = 4.0;
/// Reject road inputs with coordinates / radii beyond this (metres).
const MAX_COORD: f64 = 1.0e6;
/// Upper bound on arc discretisation segments (guards against absurd input).
const MAX_ARC_SEGMENTS: f64 = 10_000.0;

// ---------------------------------------------------------------------------
// Small numeric helpers
// ---------------------------------------------------------------------------

fn round3(x: f64) -> f64 {
    let v = (x * 1000.0).round() / 1000.0;
    if v == 0.0 {
        0.0
    } else {
        v
    }
}

fn key(p: Pt) -> Key {
    ((p[0] * SNAP).round() as i64, (p[1] * SNAP).round() as i64)
}

fn unkey(k: Key) -> Pt {
    [k.0 as f64 / SNAP, k.1 as f64 / SNAP]
}

fn min_key(a: Key, b: Key) -> Key {
    if a <= b {
        a
    } else {
        b
    }
}

fn cross(a: Pt, b: Pt) -> f64 {
    a[0] * b[1] - a[1] * b[0]
}

fn dot(a: Pt, b: Pt) -> f64 {
    a[0] * b[0] + a[1] * b[1]
}

fn dist(a: Pt, b: Pt) -> f64 {
    let dx = a[0] - b[0];
    let dy = a[1] - b[1];
    (dx * dx + dy * dy).sqrt()
}

fn shoelace(pts: &[Pt]) -> f64 {
    let n = pts.len();
    if n < 3 {
        return 0.0;
    }
    let mut s = 0.0;
    for i in 0..n {
        let a = pts[i];
        let b = pts[(i + 1) % n];
        s += a[0] * b[1] - b[0] * a[1];
    }
    0.5 * s
}

// ---------------------------------------------------------------------------
// Road parsing and centreline discretisation
// ---------------------------------------------------------------------------

struct DiscretisedRoad {
    pts: Vec<Pt>,
    width: f64,
}

fn finite_num(v: &Value) -> Option<f64> {
    let x = v.as_f64()?;
    if x.is_finite() && x.abs() <= MAX_COORD {
        Some(x)
    } else {
        None
    }
}

fn finite_angle(v: &Value) -> Option<f64> {
    let x = v.as_f64()?;
    if x.is_finite() && x.abs() <= 360_000.0 {
        Some(x)
    } else {
        None
    }
}

fn parse_point(v: &Value) -> Option<Pt> {
    let arr = v.as_array()?;
    if arr.len() != 2 {
        return None;
    }
    Some([finite_num(&arr[0])?, finite_num(&arr[1])?])
}

/// Arc discretisation: uniform angular step `seg_deg = 2*acos(1 - 0.05/r)`
/// degrees (argument clamped to [-1, 1]), `n = max(1, ceil(|sweep|/seg_deg))`,
/// points at `start + sweep * i/n` for `i = 0..=n`. Sweep may be negative.
fn arc_points(center: Pt, radius: f64, start_deg: f64, sweep_deg: f64) -> Option<Vec<Pt>> {
    if !(radius.is_finite() && radius > 0.0 && radius <= MAX_COORD) {
        return None;
    }
    if !(start_deg.is_finite() && sweep_deg.is_finite() && sweep_deg != 0.0) {
        return None;
    }
    let arg = (1.0 - 0.05 / radius).clamp(-1.0, 1.0);
    let seg_deg = 2.0 * arg.acos().to_degrees();
    let n_f = if seg_deg > 0.0 && seg_deg.is_finite() {
        (sweep_deg.abs() / seg_deg).ceil().max(1.0)
    } else {
        1.0
    };
    if !n_f.is_finite() || n_f < 1.0 || n_f > MAX_ARC_SEGMENTS {
        return None;
    }
    let n = n_f as usize;
    let mut pts = Vec::with_capacity(n + 1);
    for i in 0..=n {
        let ang_deg = start_deg + sweep_deg * (i as f64) / (n as f64);
        let ang = ang_deg.to_radians();
        pts.push([
            center[0] + radius * ang.cos(),
            center[1] + radius * ang.sin(),
        ]);
    }
    if pts
        .iter()
        .any(|p| !p[0].is_finite() || !p[1].is_finite())
    {
        return None;
    }
    Some(pts)
}

fn dedupe_open(pts: &[Pt]) -> Vec<Pt> {
    let mut out: Vec<Pt> = Vec::with_capacity(pts.len());
    for &p in pts {
        if let Some(&last) = out.last() {
            if last == p || dist(last, p) <= 1e-12 {
                continue;
            }
        }
        out.push(p);
    }
    out
}

fn parse_road(v: &Value) -> Option<DiscretisedRoad> {
    let obj = v.as_object()?;
    let width = obj.get("width_m")?.as_f64()?;
    if !width.is_finite() || width < 0.0 || width > MAX_COORD {
        return None;
    }
    let geom = obj.get("geometry")?.as_object()?;
    let kind = geom.get("kind")?.as_str()?;
    let pts = match kind {
        "polyline" => {
            let arr = geom.get("points")?.as_array()?;
            if arr.len() < 2 {
                return None;
            }
            let mut pts = Vec::with_capacity(arr.len());
            for p in arr {
                pts.push(parse_point(p)?);
            }
            pts
        }
        "arc" => {
            let center = parse_point(geom.get("center")?)?;
            let radius = finite_num(geom.get("radius")?)?;
            let start = finite_angle(geom.get("start_deg")?)?;
            let sweep = finite_angle(geom.get("sweep_deg")?)?;
            if sweep == 0.0 {
                return None;
            }
            arc_points(center, radius, start, sweep)?
        }
        _ => return None,
    };
    let pts = dedupe_open(&pts);
    Some(DiscretisedRoad { pts, width })
}

// ---------------------------------------------------------------------------
// Centreline graph: split at intersections, snap, dedupe
// ---------------------------------------------------------------------------

struct Seg {
    ka: Key,
    kb: Key,
    a: Pt,
    b: Pt,
}

fn segments_of(road: &DiscretisedRoad) -> Vec<Seg> {
    let mut out = Vec::with_capacity(road.pts.len().saturating_sub(1));
    for w in road.pts.windows(2) {
        let ka = key(w[0]);
        let kb = key(w[1]);
        if ka == kb {
            continue;
        }
        out.push(Seg {
            ka,
            kb,
            a: unkey(ka),
            b: unkey(kb),
        });
    }
    out
}

fn bbox_overlap(s1: &Seg, s2: &Seg) -> bool {
    let x0 = s1.a[0].min(s1.b[0]) - ON_TOL;
    let x1 = s1.a[0].max(s1.b[0]) + ON_TOL;
    let z0 = s1.a[1].min(s1.b[1]) - ON_TOL;
    let z1 = s1.a[1].max(s1.b[1]) + ON_TOL;
    let u0 = s2.a[0].min(s2.b[0]);
    let u1 = s2.a[0].max(s2.b[0]);
    let v0 = s2.a[1].min(s2.b[1]);
    let v1 = s2.a[1].max(s2.b[1]);
    u1 >= x0 && u0 <= x1 && v1 >= z0 && v0 <= z1
}

/// If `ep` is within tolerance of an endpoint of `other`, merge the two keys
/// (deterministically pick the smaller key).
fn snap_endpoint_key(ep: Pt, ek: Key, other: &Seg) -> Key {
    if dist(ep, other.a) <= ON_TOL {
        min_key(ek, other.ka)
    } else if dist(ep, other.b) <= ON_TOL {
        min_key(ek, other.kb)
    } else {
        ek
    }
}

fn split_pair(s1: &Seg, s2: &Seg, splits: &mut [Vec<(f64, Key)>], i: usize, j: usize) {
    let p = s1.a;
    let r = [s1.b[0] - p[0], s1.b[1] - p[1]];
    let q = s2.a;
    let s = [s2.b[0] - q[0], s2.b[1] - q[1]];
    let lr = (r[0] * r[0] + r[1] * r[1]).sqrt();
    let ls = (s[0] * s[0] + s[1] * s[1]).sqrt();
    if lr <= 0.0 || ls <= 0.0 {
        return;
    }
    let qp = [q[0] - p[0], q[1] - p[1]];
    let denom = cross(r, s);
    if denom.abs() > 1e-9 * lr * ls {
        // Not parallel: candidate proper crossing / T-junction.
        let t = cross(qp, s) / denom;
        let u = cross(qp, r) / denom;
        let tt = t * lr;
        let uu = u * ls;
        if tt >= -ON_TOL && tt <= lr + ON_TOL && uu >= -ON_TOL && uu <= ls + ON_TOL {
            let pt = [p[0] + t * r[0], p[1] + t * r[1]];
            // If the crossing lies within tolerance of any endpoint, snap to the
            // smallest such endpoint key so both segments share one node.
            let mut cand: Option<Key> = None;
            for &(ep, ek) in &[
                (s1.a, s1.ka),
                (s1.b, s1.kb),
                (s2.a, s2.ka),
                (s2.b, s2.kb),
            ] {
                if dist(ep, pt) <= ON_TOL {
                    cand = Some(match cand {
                        Some(c) => min_key(c, ek),
                        None => ek,
                    });
                }
            }
            let vkey = cand.unwrap_or_else(|| key(pt));
            splits[i].push((t.clamp(0.0, 1.0), vkey));
            splits[j].push((u.clamp(0.0, 1.0), vkey));
        }
    } else {
        // Parallel: collinear overlaps / touches are split at existing
        // endpoints only (no new vertices are invented).
        let dp = [s2.b[0] - p[0], s2.b[1] - p[1]];
        let d1 = cross(qp, r).abs() / lr;
        let d2 = cross(dp, r).abs() / lr;
        if d1 <= ON_TOL && d2 <= ON_TOL {
            for &(ep, ek) in &[(s2.a, s2.ka), (s2.b, s2.kb)] {
                let w = [ep[0] - p[0], ep[1] - p[1]];
                let t = dot(w, r) / (lr * lr);
                let tt = t * lr;
                if tt >= -ON_TOL && tt <= lr + ON_TOL {
                    let vk = snap_endpoint_key(ep, ek, s1);
                    splits[i].push((t.clamp(0.0, 1.0), vk));
                }
            }
            for &(ep, ek) in &[(s1.a, s1.ka), (s1.b, s1.kb)] {
                let w = [ep[0] - q[0], ep[1] - q[1]];
                let u = dot(w, s) / (ls * ls);
                let uu = u * ls;
                if uu >= -ON_TOL && uu <= ls + ON_TOL {
                    let vk = snap_endpoint_key(ep, ek, s2);
                    splits[j].push((u.clamp(0.0, 1.0), vk));
                }
            }
        }
    }
}

/// Build the undirected planar graph edges (node keys) after splitting every
/// segment at all pairwise intersection points.
fn split_edges(segments: &[Seg]) -> Vec<(Key, Key)> {
    let n = segments.len();
    let mut splits: Vec<Vec<(f64, Key)>> = vec![Vec::new(); n];
    for i in 0..n {
        for j in (i + 1)..n {
            if bbox_overlap(&segments[i], &segments[j]) {
                split_pair(&segments[i], &segments[j], &mut splits, i, j);
            }
        }
    }
    let mut edge_set: HashSet<(Key, Key)> = HashSet::new();
    let mut edge_list: Vec<(Key, Key)> = Vec::new();
    for i in 0..n {
        let s = &segments[i];
        let r = [s.b[0] - s.a[0], s.b[1] - s.a[1]];
        let len = (r[0] * r[0] + r[1] * r[1]).sqrt();
        if len <= 0.0 {
            continue;
        }
        let t_eps = ON_TOL / len;
        let mut at_start: Option<Key> = None;
        let mut at_end: Option<Key> = None;
        let mut mid: Vec<(f64, Key)> = Vec::new();
        for &(t, k) in &splits[i] {
            if t <= t_eps {
                at_start = Some(match at_start {
                    Some(p) => min_key(p, k),
                    None => k,
                });
            } else if t >= 1.0 - t_eps {
                at_end = Some(match at_end {
                    Some(p) => min_key(p, k),
                    None => k,
                });
            } else {
                mid.push((t, k));
            }
        }
        mid.sort_by(|x, y| x.0.total_cmp(&y.0).then_with(|| x.1.cmp(&y.1)));
        let mut chain: Vec<Key> = Vec::with_capacity(mid.len() + 2);
        chain.push(at_start.unwrap_or(s.ka));
        for &(_, k) in &mid {
            if chain.last() != Some(&k) {
                chain.push(k);
            }
        }
        let endk = at_end.unwrap_or(s.kb);
        if chain.last() != Some(&endk) {
            chain.push(endk);
        }
        for w in chain.windows(2) {
            if w[0] != w[1] {
                let e = if w[0] < w[1] {
                    (w[0], w[1])
                } else {
                    (w[1], w[0])
                };
                if edge_set.insert(e) {
                    edge_list.push(e);
                }
            }
        }
    }
    edge_list
}

// ---------------------------------------------------------------------------
// Half-edge face traversal
// ---------------------------------------------------------------------------

struct Graph {
    nodes: Vec<Key>,
    edges: Vec<(usize, usize)>,
    /// Outgoing half-edge ids per node, sorted by angle (CCW, ascending atan2).
    adj: Vec<Vec<usize>>,
    /// Position of each half-edge inside `adj[origin]`.
    pos: Vec<usize>,
}

fn build_graph(edge_list: &[(Key, Key)]) -> Graph {
    let mut index: BTreeMap<Key, usize> = BTreeMap::new();
    let mut nodes: Vec<Key> = Vec::new();
    let get_node = |k: Key, nodes: &mut Vec<Key>, index: &mut BTreeMap<Key, usize>| -> usize {
        if let Some(&i) = index.get(&k) {
            i
        } else {
            let i = nodes.len();
            nodes.push(k);
            index.insert(k, i);
            i
        }
    };
    let mut edges: Vec<(usize, usize)> = Vec::with_capacity(edge_list.len());
    for &(a, b) in edge_list {
        let u = get_node(a, &mut nodes, &mut index);
        let v = get_node(b, &mut nodes, &mut index);
        if u != v {
            edges.push((u, v));
        }
    }
    let m = edges.len();
    let mut adj: Vec<Vec<usize>> = vec![Vec::new(); nodes.len()];
    for (e, &(u, v)) in edges.iter().enumerate() {
        adj[u].push(2 * e);
        adj[v].push(2 * e + 1);
    }
    let origin = |he: usize| -> usize {
        let (u, v) = edges[he / 2];
        if he % 2 == 0 {
            u
        } else {
            v
        }
    };
    let target = |he: usize| -> usize {
        let (u, v) = edges[he / 2];
        if he % 2 == 0 {
            v
        } else {
            u
        }
    };
    let mut angle_key: Vec<(f64, Key)> = vec![(0.0, (0, 0)); 2 * m];
    for he in 0..2 * m {
        let p = unkey(nodes[origin(he)]);
        let q = unkey(nodes[target(he)]);
        angle_key[he] = ((q[1] - p[1]).atan2(q[0] - p[0]), nodes[target(he)]);
    }
    for list in adj.iter_mut() {
        list.sort_by(|&x, &y| {
            angle_key[x]
                .0
                .total_cmp(&angle_key[y].0)
                .then_with(|| angle_key[x].1.cmp(&angle_key[y].1))
        });
    }
    let mut pos = vec![0usize; 2 * m];
    for list in adj.iter() {
        for (idx, &he) in list.iter().enumerate() {
            pos[he] = idx;
        }
    }
    Graph {
        nodes,
        edges,
        adj,
        pos,
    }
}

/// Remove dead-end spikes (immediate backtracks) from a closed vertex walk.
fn clean_cycle(nodes: &[usize]) -> Vec<usize> {
    let mut c = nodes.to_vec();
    loop {
        if c.len() <= 2 {
            break;
        }
        let mut changed = false;
        // Collapse adjacent duplicate vertices (cyclically).
        let mut i = 0;
        while i < c.len() && c.len() > 2 {
            let j = (i + 1) % c.len();
            if c[i] == c[j] {
                c.remove(j);
                changed = true;
                if j == 0 {
                    i = 0;
                }
            } else {
                i += 1;
            }
        }
        // Remove spike tips: a vertex whose cyclic neighbours are the same node.
        let n = c.len();
        if n >= 3 {
            let mut out = Vec::with_capacity(n);
            let mut removed = false;
            for k in 0..n {
                let prev = c[(k + n - 1) % n];
                let next = c[(k + 1) % n];
                if prev == next {
                    removed = true;
                } else {
                    out.push(c[k]);
                }
            }
            if removed {
                c = out;
                changed = true;
            }
        }
        if !changed {
            break;
        }
    }
    c
}

fn collinear_between(a: Pt, b: Pt, c: Pt, tol: f64) -> bool {
    let ac = [c[0] - a[0], c[1] - a[1]];
    let ab = [b[0] - a[0], b[1] - a[1]];
    let bc = [c[0] - b[0], c[1] - b[1]];
    let lac = (ac[0] * ac[0] + ac[1] * ac[1]).sqrt();
    if lac <= 0.0 {
        return true;
    }
    if (ab[0] * ac[1] - ab[1] * ac[0]).abs() / lac > tol {
        return false;
    }
    dot(ab, bc) >= 0.0
}

/// Drop vertices of a closed ring that lie (within `tol`) on the straight
/// segment between their neighbours.
fn simplify_collinear_closed(pts: &[Pt], tol: f64) -> Vec<Pt> {
    let mut ring: Vec<Pt> = pts.to_vec();
    loop {
        let n = ring.len();
        if n < 3 {
            break;
        }
        let mut out: Vec<Pt> = Vec::with_capacity(n);
        let mut removed = false;
        for i in 0..n {
            let a = ring[(i + n - 1) % n];
            let b = ring[i];
            let c = ring[(i + 1) % n];
            if collinear_between(a, b, c, tol) {
                removed = true;
            } else {
                out.push(b);
            }
        }
        if !removed {
            break;
        }
        ring = out;
        if ring.len() < 3 {
            break;
        }
    }
    ring
}

/// Bounded faces: closed loops of the planar graph with positive shoelace
/// area, traced CCW, dead-end spikes removed, collinear vertices simplified.
fn face_polygons(segments: &[Seg]) -> Vec<Contour> {
    let edge_list = split_edges(segments);
    let g = build_graph(&edge_list);
    let m = g.edges.len();
    if m == 0 {
        return Vec::new();
    }
    let he_count = 2 * m;
    let origin = |he: usize| -> usize {
        let (u, v) = g.edges[he / 2];
        if he % 2 == 0 {
            u
        } else {
            v
        }
    };
    let target = |he: usize| -> usize {
        let (u, v) = g.edges[he / 2];
        if he % 2 == 0 {
            v
        } else {
            u
        }
    };
    let next_of = |he: usize| -> usize {
        let arrival = target(he);
        let twin = he ^ 1;
        let list = &g.adj[arrival];
        let deg = list.len();
        let idx = g.pos[twin];
        list[(idx + deg - 1) % deg]
    };
    let mut visited = vec![false; he_count];
    let mut faces: Vec<Contour> = Vec::new();
    for start in 0..he_count {
        if visited[start] {
            continue;
        }
        let mut walk: Vec<usize> = Vec::new();
        let mut he = start;
        loop {
            if visited[he] {
                break;
            }
            visited[he] = true;
            walk.push(origin(he));
            he = next_of(he);
            if he == start {
                break;
            }
        }
        let clean = clean_cycle(&walk);
        if clean.len() < 3 {
            continue;
        }
        let pts: Contour = clean.iter().map(|&v| unkey(g.nodes[v])).collect();
        if shoelace(&pts) <= TINY_AREA {
            continue;
        }
        let simp = simplify_collinear_closed(&pts, COLLINEAR_TOL);
        if simp.len() < 3 {
            continue;
        }
        let mut ring = simp;
        let mut area = shoelace(&ring);
        if area <= TINY_AREA {
            continue;
        }
        if area < 0.0 {
            ring.reverse();
            area = -area;
        }
        let _ = area;
        faces.push(ring);
    }
    faces
}

// ---------------------------------------------------------------------------
// Road stroke: per-segment rectangles + mitred join wedges
// ---------------------------------------------------------------------------

/// Append the stroke pieces of one centreline: one rectangle per segment and,
/// at every interior bend, one join wedge on the outer side of the turn. The
/// two open ends of the centreline get square caps (the first/last segment is
/// extended by half a width); interior segment ends are not extended. The join
/// wedge is the mitred quad when the miter length is <= `MITER_LIMIT` *
/// half-width, else a bevel triangle. All pieces are emitted CCW so their
/// NonZero union is the stroke; the union is computed later with `i_overlay`.
fn stroke_pieces(pts: &[Pt], width: f64, out: &mut Vec<Contour>) {
    if !width.is_finite() || width <= 0.0 {
        return;
    }
    let h = width / 2.0;
    if !h.is_finite() || h <= 0.0 {
        return;
    }
    let cl = dedupe_open(pts);
    if cl.len() < 2 {
        return;
    }
    let push_ccw = |mut poly: Contour, out: &mut Vec<Contour>| {
        let a = shoelace(&poly);
        if a.abs() <= 1e-12 {
            return;
        }
        if a < 0.0 {
            poly.reverse();
        }
        out.push(poly);
    };
    // Per-segment rectangles. Only the two open ends of the centreline are
    // extended by half a width (square caps); interior joints get mitred join
    // wedges below. Square caps at the endpoint let L/T junctions of separate
    // road records cover their corner squares.
    let seg_count = cl.len() - 1;
    for (si, w) in cl.windows(2).enumerate() {
        let p = w[0];
        let q = w[1];
        let d = [q[0] - p[0], q[1] - p[1]];
        let len = (d[0] * d[0] + d[1] * d[1]).sqrt();
        if len <= 1e-12 {
            continue;
        }
        let ux = d[0] / len;
        let uz = d[1] / len;
        let ext_start = if si == 0 { h } else { 0.0 };
        let ext_end = if si + 1 == seg_count { h } else { 0.0 };
        let p = [p[0] - ext_start * ux, p[1] - ext_start * uz];
        let q = [q[0] + ext_end * ux, q[1] + ext_end * uz];
        let n = [-uz, ux]; // left normal
        let a = [p[0] + h * n[0], p[1] + h * n[1]];
        let b = [p[0] - h * n[0], p[1] - h * n[1]];
        let c = [q[0] - h * n[0], q[1] - h * n[1]];
        let e = [q[0] + h * n[0], q[1] + h * n[1]];
        push_ccw(vec![a, b, c, e], out);
    }
    // Join wedges at interior vertices.
    for i in 1..cl.len() - 1 {
        let p0 = cl[i - 1];
        let p = cl[i];
        let p2 = cl[i + 1];
        let d0 = [p[0] - p0[0], p[1] - p0[1]];
        let d1 = [p2[0] - p[0], p2[1] - p[1]];
        let l0 = (d0[0] * d0[0] + d0[1] * d0[1]).sqrt();
        let l1 = (d1[0] * d1[0] + d1[1] * d1[1]).sqrt();
        if l0 <= 1e-12 || l1 <= 1e-12 {
            continue;
        }
        let d0 = [d0[0] / l0, d0[1] / l0];
        let d1 = [d1[0] / l1, d1[1] / l1];
        let cr = cross(d0, d1);
        if cr.abs() <= 1e-12 {
            // Straight continuation (rectangles meet flush) or exact reversal
            // (the two rectangles already cover the full width).
            continue;
        }
        // Outer side of the turn: right side for a left turn, left for right.
        let s = if cr > 0.0 { -1.0 } else { 1.0 };
        let o0 = [-d0[1] * s, d0[0] * s];
        let o1 = [-d1[1] * s, d1[0] * s];
        let a = [p[0] + h * o0[0], p[1] + h * o0[1]];
        let b = [p[0] + h * o1[0], p[1] + h * o1[1]];
        let dd = dot(d0, d1).clamp(-1.0, 1.0);
        let denom = 1.0 + dd;
        let mitre_ok = if denom > 1e-12 {
            let mx = (o0[0] + o1[0]) / denom;
            let mz = (o0[1] + o1[1]) / denom;
            (mx * mx + mz * mz).sqrt() <= MITER_LIMIT
        } else {
            false
        };
        if mitre_ok {
            let mp = [p[0] + h * (o0[0] + o1[0]) / denom, p[1] + h * (o0[1] + o1[1]) / denom];
            push_ccw(vec![p, a, mp, b], out);
        } else {
            push_ccw(vec![p, a, b], out);
        }
    }
}

// ---------------------------------------------------------------------------
// Boolean overlay wrapper (i_overlay 9.5.0)
// ---------------------------------------------------------------------------

fn overlay(
    subj: &[Contour],
    clip: &[Contour],
    rule: OverlayRule,
    fill: FillRule,
) -> Option<Vec<Shape>> {
    let sanitise = |cs: &[Contour]| -> Option<Vec<Contour>> {
        let mut out = Vec::with_capacity(cs.len());
        for c in cs {
            if c.len() < 3 {
                continue;
            }
            if c.iter().any(|p| !p[0].is_finite() || !p[1].is_finite()) {
                return None;
            }
            out.push(c.clone());
        }
        Some(out)
    };
    let s = sanitise(subj)?;
    if s.is_empty() {
        return Some(Vec::new());
    }
    let c = sanitise(clip)?;
    let result = catch_unwind(AssertUnwindSafe(|| {
        FloatOverlay::<[f64; 2], i64>::from_subj_and_clip(&s, &c).overlay(rule, fill)
    }))
    .ok()?;
    Some(result)
}

// ---------------------------------------------------------------------------
// Output rings: round3, dedupe, collinear drop, orientation, simplicity
// ---------------------------------------------------------------------------

fn dedupe_closed(pts: &[Pt]) -> Contour {
    let mut out: Contour = Vec::with_capacity(pts.len());
    for &p in pts {
        if out.last() != Some(&p) {
            out.push(p);
        }
    }
    while out.len() > 1 && out.first() == out.last() {
        out.pop();
    }
    out
}

fn to_mm(p: Pt) -> (i64, i64) {
    ((p[0] * 1000.0).round() as i64, (p[1] * 1000.0).round() as i64)
}

fn orient_mm(a: (i64, i64), b: (i64, i64), c: (i64, i64)) -> i128 {
    (b.0 - a.0) as i128 * (c.1 - a.1) as i128 - (b.1 - a.1) as i128 * (c.0 - a.0) as i128
}

fn on_seg_mm(a: (i64, i64), b: (i64, i64), p: (i64, i64)) -> bool {
    p.0 >= a.0.min(b.0)
        && p.0 <= a.0.max(b.0)
        && p.1 >= a.1.min(b.1)
        && p.1 <= a.1.max(b.1)
}

fn segments_intersect_mm(a: (i64, i64), b: (i64, i64), c: (i64, i64), d: (i64, i64)) -> bool {
    let o1 = orient_mm(a, b, c);
    let o2 = orient_mm(a, b, d);
    let o3 = orient_mm(c, d, a);
    let o4 = orient_mm(c, d, b);
    if ((o1 > 0 && o2 < 0) || (o1 < 0 && o2 > 0)) && ((o3 > 0 && o4 < 0) || (o3 < 0 && o4 > 0)) {
        return true;
    }
    if o1 == 0 && on_seg_mm(a, b, c) {
        return true;
    }
    if o2 == 0 && on_seg_mm(a, b, d) {
        return true;
    }
    if o3 == 0 && on_seg_mm(c, d, a) {
        return true;
    }
    if o4 == 0 && on_seg_mm(c, d, b) {
        return true;
    }
    false
}

/// Exact simplicity test on mm coordinates: all vertices distinct and no two
/// non-adjacent edges intersect or touch.
fn ring_is_simple(pts: &[Pt]) -> bool {
    let n = pts.len();
    if n < 3 {
        return false;
    }
    let mm: Vec<(i64, i64)> = pts.iter().map(|&p| to_mm(p)).collect();
    for i in 0..n {
        for j in (i + 1)..n {
            if mm[i] == mm[j] {
                return false;
            }
        }
    }
    for i in 0..n {
        let a = mm[i];
        let b = mm[(i + 1) % n];
        for j in (i + 1)..n {
            if (i + 1) % n == j || (j + 1) % n == i {
                continue;
            }
            let c = mm[j];
            let d = mm[(j + 1) % n];
            if segments_intersect_mm(a, b, c, d) {
                return false;
            }
        }
    }
    true
}

/// Round a boolean-output ring to mm, remove duplicate and collinear
/// vertices, enforce orientation (`ccw = true` for outer rings, `false` for
/// holes) and require simplicity. Returns the ring and its signed area
/// (positive for CCW, negative for CW).
fn process_ring(ring: &[Pt], ccw: bool) -> Option<(Contour, f64)> {
    let rounded: Contour = ring.iter().map(|p| [round3(p[0]), round3(p[1])]).collect();
    let mut pts = dedupe_closed(&rounded);
    pts = simplify_collinear_closed(&pts, COLLINEAR_TOL);
    pts = dedupe_closed(&pts);
    if pts.len() < 3 {
        return None;
    }
    let mut area = shoelace(&pts);
    if area.abs() <= TINY_AREA {
        return None;
    }
    if (area > 0.0) != ccw {
        pts.reverse();
        area = -area;
    }
    if !ring_is_simple(&pts) {
        return None;
    }
    Some((pts, area))
}

// ---------------------------------------------------------------------------
// Block assembly, sorting, JSON
// ---------------------------------------------------------------------------

struct Block {
    polygon: Contour,
    holes: Vec<Contour>,
    area_m2: f64,
    sort_centroid: (i64, i64),
}

fn polygon_centroid(pts: &[Pt]) -> Pt {
    let n = pts.len();
    let mut a2 = 0.0;
    let mut cx = 0.0;
    let mut cz = 0.0;
    for i in 0..n {
        let p = pts[i];
        let q = pts[(i + 1) % n];
        let cr = p[0] * q[1] - q[0] * p[1];
        a2 += cr;
        cx += (p[0] + q[0]) * cr;
        cz += (p[1] + q[1]) * cr;
    }
    if a2.abs() <= f64::EPSILON || n == 0 {
        let inv = if n == 0 { 0.0 } else { 1.0 / n as f64 };
        return [
            pts.iter().map(|p| p[0]).sum::<f64>() * inv,
            pts.iter().map(|p| p[1]).sum::<f64>() * inv,
        ];
    }
    [cx / (3.0 * a2), cz / (3.0 * a2)]
}

fn cmp_contour(a: &Contour, b: &Contour) -> std::cmp::Ordering {
    a.len().cmp(&b.len()).then_with(|| {
        for (p, q) in a.iter().zip(b.iter()) {
            let o = to_mm(*p).cmp(&to_mm(*q));
            if o != std::cmp::Ordering::Equal {
                return o;
            }
        }
        std::cmp::Ordering::Equal
    })
}

fn cmp_block(a: &Block, b: &Block) -> std::cmp::Ordering {
    a.sort_centroid
        .cmp(&b.sort_centroid)
        .then_with(|| a.area_m2.total_cmp(&b.area_m2))
        .then_with(|| cmp_contour(&a.polygon, &b.polygon))
        .then_with(|| a.holes.len().cmp(&b.holes.len()))
        .then_with(|| {
            for (ha, hb) in a.holes.iter().zip(b.holes.iter()) {
                let o = cmp_contour(ha, hb);
                if o != std::cmp::Ordering::Equal {
                    return o;
                }
            }
            std::cmp::Ordering::Equal
        })
}

fn point_on_segment(p: Pt, a: Pt, b: Pt) -> bool {
    let ab = [b[0] - a[0], b[1] - a[1]];
    let ap = [p[0] - a[0], p[1] - a[1]];
    let lab = (ab[0] * ab[0] + ab[1] * ab[1]).sqrt();
    if lab <= 0.0 {
        return dist(p, a) <= 1e-9;
    }
    if (ab[0] * ap[1] - ab[1] * ap[0]).abs() / lab > 1e-9 {
        return false;
    }
    let d = dot(ap, ab);
    d >= -1e-9 * lab && d <= lab * lab + 1e-9 * lab
}

/// Strict point-in-ring test (boundary counts as outside).
fn point_strictly_in_ring(p: Pt, ring: &[Pt]) -> bool {
    let n = ring.len();
    if n < 3 {
        return false;
    }
    for i in 0..n {
        if point_on_segment(p, ring[i], ring[(i + 1) % n]) {
            return false;
        }
    }
    let mut inside = false;
    for i in 0..n {
        let a = ring[i];
        let b = ring[(i + 1) % n];
        if (a[1] > p[1]) != (b[1] > p[1]) {
            let x = a[0] + (p[1] - a[1]) * (b[0] - a[0]) / (b[1] - a[1]);
            if p[0] < x {
                inside = !inside;
            }
        }
    }
    inside
}

fn compute_blocks(roads: &[Value]) -> Vec<Block> {
    let parsed: Vec<DiscretisedRoad> = roads.iter().filter_map(parse_road).collect();
    if parsed.is_empty() {
        return Vec::new();
    }
    let mut segments: Vec<Seg> = Vec::new();
    for r in &parsed {
        segments.extend(segments_of(r));
    }
    if segments.is_empty() {
        return Vec::new();
    }
    let faces = face_polygons(&segments);
    if faces.is_empty() {
        return Vec::new();
    }
    // Road strokes: union of all rectangle + join pieces.
    let mut pieces: Vec<Contour> = Vec::new();
    for r in &parsed {
        stroke_pieces(&r.pts, r.width, &mut pieces);
    }
    let clip_contours: Vec<Contour> = if pieces.is_empty() {
        Vec::new()
    } else {
        match overlay(
            &pieces,
            &[],
            OverlayRule::Subject,
            FillRule::NonZero,
        ) {
            Some(shapes) => shapes.into_iter().flatten().collect(),
            None => return Vec::new(),
        }
    };
    // Only top-level bounded faces seed the boolean: a positive loop strictly
    // inside another positive loop (a disconnected island loop, e.g. a closed
    // ring road inside a block) is part of the enclosing face's region and is
    // already inside the enclosing loop's polygon; subtracting the strokes
    // from that polygon yields the island as its own shape (and the enclosing
    // block carries the surrounding hole). This keeps the blocks disjoint and
    // never emits the same region twice.
    let areas: Vec<f64> = faces.iter().map(|f| shoelace(f)).collect();
    let mut nested = vec![false; faces.len()];
    for i in 0..faces.len() {
        for j in 0..faces.len() {
            if i != j
                && areas[j] > areas[i]
                && faces[i].iter().any(|&p| point_strictly_in_ring(p, &faces[j]))
            {
                nested[i] = true;
                break;
            }
        }
    }
    let mut blocks: Vec<Block> = Vec::new();
    for (fi, face) in faces.into_iter().enumerate() {
        if nested[fi] {
            continue;
        }
        let shapes: Vec<Shape> = if clip_contours.is_empty() {
            vec![vec![face]]
        } else {
            match overlay(
                &[face],
                &clip_contours,
                OverlayRule::Difference,
                FillRule::NonZero,
            ) {
                Some(s) => s,
                None => continue,
            }
        };
        for shape in shapes {
            if shape.is_empty() {
                continue;
            }
            let (polygon, outer_area) = match process_ring(&shape[0], true) {
                Some(v) => v,
                None => continue,
            };
            let mut holes: Vec<Contour> = Vec::new();
            let mut hole_area = 0.0;
            for h in &shape[1..] {
                if let Some((hc, ha)) = process_ring(h, false) {
                    hole_area += ha.abs();
                    holes.push(hc);
                }
            }
            let area = outer_area - hole_area;
            if area <= TINY_AREA {
                continue;
            }
            let area_m2 = round3(area);
            if area_m2 <= 0.0 {
                continue;
            }
            let cent = polygon_centroid(&polygon);
            let sort_centroid = ((cent[0] * 1000.0).round() as i64, (cent[1] * 1000.0).round() as i64);
            blocks.push(Block {
                polygon,
                holes,
                area_m2,
                sort_centroid,
            });
        }
    }
    blocks.sort_by(cmp_block);
    blocks
}

fn fnum(x: f64) -> Value {
    let x = if x == 0.0 { 0.0 } else { x };
    Number::from_f64(x).map(Value::Number).unwrap_or(Value::Null)
}

fn contour_value(c: &Contour) -> Value {
    Value::Array(
        c.iter()
            .map(|p| Value::Array(vec![fnum(p[0]), fnum(p[1])]))
            .collect(),
    )
}

/// Input: the canonical `roads` array (each element exactly the dump road
/// record: id, geometry {kind:"polyline",points:[[x,z],..]} or
/// {kind:"arc",center,radius,start_deg,sweep_deg}, width_m, ...). Returns the
/// canonical `blocks` array (each: area_m2, [holes], id "bN", polygon),
/// deterministic: sorted by centroid x then z (rounded to mm), numbered b1,
/// b2, ... Always `Value::Array`; malformed roads are skipped and never panic.
pub fn blocks_value(roads: &[Value]) -> Value {
    let blocks = catch_unwind(AssertUnwindSafe(|| compute_blocks(roads))).unwrap_or_default();
    let mut arr = Vec::with_capacity(blocks.len());
    for (i, b) in blocks.iter().enumerate() {
        let mut m = Map::new();
        m.insert(String::from("area_m2"), fnum(b.area_m2));
        if !b.holes.is_empty() {
            m.insert(
                String::from("holes"),
                Value::Array(b.holes.iter().map(contour_value).collect()),
            );
        }
        m.insert(String::from("id"), Value::String(format!("b{}", i + 1)));
        m.insert(String::from("polygon"), contour_value(&b.polygon));
        arr.push(Value::Object(m));
    }
    Value::Array(arr)
}

// ---------------------------------------------------------------------------
// Unit tests (pure geometry, independent of State / commands)
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn road_poly(pts: &[(f64, f64)], width: f64) -> Value {
        json!({
            "id": "r",
            "width_m": width,
            "geometry": {
                "kind": "polyline",
                "points": pts.iter().map(|p| json!([p.0, p.1])).collect::<Vec<_>>()
            }
        })
    }

    fn road_arc(center: (f64, f64), radius: f64, start: f64, sweep: f64, width: f64) -> Value {
        json!({
            "id": "r",
            "width_m": width,
            "geometry": {
                "kind": "arc",
                "center": [center.0, center.1],
                "radius": radius,
                "start_deg": start,
                "sweep_deg": sweep
            }
        })
    }

    fn blocks(roads: &[Value]) -> Vec<Value> {
        blocks_value(roads)
            .as_array()
            .expect("blocks must be an array")
            .clone()
    }

    fn ring_of(v: &Value) -> Vec<Pt> {
        v.as_array()
            .unwrap()
            .iter()
            .map(|p| [p[0].as_f64().unwrap(), p[1].as_f64().unwrap()])
            .collect()
    }

    fn point_in_ring(p: Pt, ring: &[Pt]) -> bool {
        // Ray casting, boundary counts as inside for the 0.5 m offsets used.
        let n = ring.len();
        let mut inside = false;
        for i in 0..n {
            let a = ring[i];
            let b = ring[(i + 1) % n];
            let cond = (a[1] > p[1]) != (b[1] > p[1]);
            if cond {
                let x = a[0] + (p[1] - a[1]) * (b[0] - a[0]) / (b[1] - a[1]);
                if p[0] < x {
                    inside = !inside;
                }
            }
        }
        inside
    }

    fn graph_degrees(roads: &[Value]) -> Vec<(Key, usize)> {
        let parsed: Vec<DiscretisedRoad> = roads.iter().filter_map(parse_road).collect();
        let mut segs = Vec::new();
        for r in &parsed {
            segs.extend(segments_of(r));
        }
        let edges = split_edges(&segs);
        let g = build_graph(&edges);
        let mut out = Vec::new();
        for v in 0..g.nodes.len() {
            out.push((g.nodes[v], g.adj[v].len()));
        }
        out
    }

    // ---- discretisation -------------------------------------------------

    #[test]
    fn arc_discretisation_step_count_and_sagitta() {
        // r = 80: seg_deg = 2*acos(1 - 0.05/80) = 4.0514 deg -> 60 deg => 15, 120 deg => 30.
        let p = arc_points([0.0, 0.0], 80.0, -30.0, 60.0).unwrap();
        assert_eq!(p.len(), 16);
        let p2 = arc_points([0.0, 0.0], 80.0, -30.0, 120.0).unwrap();
        assert_eq!(p2.len(), 31);
        // 90 deg at r = 100: seg_deg = 2*acos(0.9995) = 3.6242 deg -> n = 25.
        let p3 = arc_points([0.0, 0.0], 100.0, 0.0, 90.0).unwrap();
        assert_eq!(p3.len(), 26);
        // Negative sweep goes clockwise and keeps the same count.
        let pn = arc_points([0.0, 0.0], 80.0, 30.0, -60.0).unwrap();
        assert_eq!(pn.len(), p.len());
        assert!(pn[1][1] < pn[0][1]);
        assert!((pn.last().unwrap()[0] - 80.0 * (30.0_f64).to_radians().cos()).abs() < 1e-9);

        for &(r, sweep) in &[
            (0.03, 45.0),
            (0.05, 180.0),
            (0.1, 90.0),
            (1.0, 120.0),
            (10.0, 60.0),
            (80.0, 120.0),
            (500.0, 359.0),
            (80.0, -240.0),
        ] {
            let pts = arc_points([10.0, -5.0], r, 15.0, sweep).unwrap();
            let arg = (1.0 - 0.05 / r).clamp(-1.0, 1.0);
            let seg_deg = 2.0 * arg.acos().to_degrees();
            let n = ((sweep.abs() / seg_deg).ceil() as usize).max(1);
            assert_eq!(pts.len(), n + 1, "count for r={} sweep={}", r, sweep);
            let step = sweep.abs() / n as f64;
            let sagitta = if r * (step.to_radians() / 2.0).cos() >= 0.0 {
                r * (1.0 - (step.to_radians() / 2.0).cos())
            } else {
                r
            };
            assert!(sagitta <= 0.05 + 1e-9, "sagitta {} > 0.05 for r={} sweep={}", sagitta, r, sweep);
            // Consecutive points stay within the radius ball.
            for w in pts.windows(2) {
                let c = dist(w[0], w[1]);
                assert!(c <= 2.0 * r + 1e-9);
            }
        }
    }

    #[test]
    fn malformed_roads_never_panic() {
        let bad = vec![
            Value::Null,
            json!(3),
            json!("road"),
            json!([]),
            json!({}),
            json!({"id":"r1"}),
            json!({"id":"r1","width_m":"wide","geometry":{"kind":"polyline","points":[[0,0],[1,0]]}}),
            json!({"id":"r1","width_m":10.0,"geometry":null}),
            json!({"id":"r1","width_m":10.0,"geometry":{"kind":"polyline","points":[[0,0]]}}),
            json!({"id":"r1","width_m":10.0,"geometry":{"kind":"polyline","points":[[0,0],[1,"x"]]}}),
            json!({"id":"r1","width_m":10.0,"geometry":{"kind":"spline","points":[[0,0],[1,0]]}}),
            json!({"id":"r1","width_m":10.0,"geometry":{"kind":"arc","center":[0,0],"radius":0.0,"start_deg":0.0,"sweep_deg":60.0}}),
            json!({"id":"r1","width_m":10.0,"geometry":{"kind":"arc","center":[0,0],"radius":-5.0,"start_deg":0.0,"sweep_deg":60.0}}),
            json!({"id":"r1","width_m":10.0,"geometry":{"kind":"arc","center":[0,0],"radius":50.0,"start_deg":0.0,"sweep_deg":0.0}}),
            json!({"id":"r1","width_m":10.0,"geometry":{"kind":"arc","center":[0,0],"radius":1e-12,"start_deg":0.0,"sweep_deg":360.0}}),
            json!({"id":"r1","width_m":10.0,"geometry":{"kind":"arc","center":[0,0],"radius":50.0,"start_deg":0.0,"sweep_deg":360000.0}}),
            json!({"id":"r1","width_m":10.0,"geometry":{"kind":"arc","center":[0,0],"radius":1e300,"start_deg":0.0,"sweep_deg":60.0}}),
            json!({"id":"r1","width_m":10.0,"geometry":{"kind":"polyline","points":[[0,0],[1e300,0]]}}),
            json!({"id":"r1","width_m":10.0,"geometry":{"kind":"polyline","points":[[0,0],[0,0],[0,0]]}}),
            json!({"id":"r1","width_m":-3.0,"geometry":{"kind":"polyline","points":[[0,0],[10,0]]}}),
            json!({"id":"r1","width_m":0.0,"geometry":{"kind":"polyline","points":[[0,0],[10,0]]}}),
        ];
        let out = blocks_value(&bad);
        assert!(out.is_array());
        let out2 = blocks_value(&[]);
        assert_eq!(out2, json!([]));
    }

    // ---- graph ----------------------------------------------------------

    #[test]
    fn graph_splits_at_crossing_and_t_junction() {
        // X crossing at (50, 0).
        let roads = vec![
            road_poly(&[(0.0, 0.0), (100.0, 0.0)], 10.0),
            road_poly(&[(50.0, -50.0), (50.0, 50.0)], 10.0),
        ];
        let deg = graph_degrees(&roads);
        assert!(deg.contains(&(key([50.0, 0.0]), 4)), "no degree-4 crossing node: {:?}", deg);
        // No bounded face from an open X.
        assert!(blocks(&roads).is_empty());

        // T junction: endpoint (50,0) touches the interior of the horizontal road.
        let roads = vec![
            road_poly(&[(0.0, 0.0), (100.0, 0.0)], 10.0),
            road_poly(&[(50.0, 0.0), (50.0, 50.0)], 10.0),
        ];
        let deg = graph_degrees(&roads);
        assert!(deg.contains(&(key([50.0, 0.0]), 3)), "no degree-3 T node: {:?}", deg);
        assert!(blocks(&roads).is_empty());
    }

    #[test]
    fn graph_splits_within_tolerance_snapped_endpoints() {
        // Endpoint 1e-6 off the other road still snaps into one node (T junction).
        let roads = vec![
            road_poly(&[(0.0, 0.0), (100.0, 0.0)], 10.0),
            road_poly(&[(50.0, 0.000001), (50.0, 50.0)], 10.0),
        ];
        let deg = graph_degrees(&roads);
        // The T node is snapped to the side road's endpoint key (50, 1e-6).
        let (k, d) = deg
            .iter()
            .filter(|(k, _)| (k.0 as f64 / SNAP - 50.0).abs() <= ON_TOL && (k.1 as f64 / SNAP).abs() <= ON_TOL)
            .max_by_key(|(_, d)| *d)
            .copied()
            .expect("T node missing");
        assert_eq!(d, 3, "T node degree at {:?}: {:?}", k, deg);
    }

    #[test]
    fn collinear_overlap_and_duplicate_roads_are_noops() {
        // Square 100x100, width 17.5, bottom side made of two overlapping
        // collinear roads (0..70 and 30..100): same block as the plain square.
        let plain = vec![
            road_poly(&[(0.0, 0.0), (100.0, 0.0)], 17.5),
            road_poly(&[(100.0, 0.0), (100.0, 100.0)], 17.5),
            road_poly(&[(100.0, 100.0), (0.0, 100.0)], 17.5),
            road_poly(&[(0.0, 100.0), (0.0, 0.0)], 17.5),
        ];
        let overlap = vec![
            road_poly(&[(0.0, 0.0), (70.0, 0.0)], 17.5),
            road_poly(&[(30.0, 0.0), (100.0, 0.0)], 17.5),
            road_poly(&[(100.0, 0.0), (100.0, 100.0)], 17.5),
            road_poly(&[(100.0, 100.0), (0.0, 100.0)], 17.5),
            road_poly(&[(0.0, 100.0), (0.0, 0.0)], 17.5),
        ];
        let a = blocks(&plain);
        let b = blocks(&overlap);
        assert_eq!(a.len(), 1);
        assert_eq!(a, b, "collinear overlap changed the block");
        // Exact duplicate of one side road is also a no-op.
        let mut dup = plain.clone();
        dup.push(road_poly(&[(0.0, 0.0), (100.0, 0.0)], 17.5));
        assert_eq!(a, blocks(&dup));
    }

    #[test]
    fn x_crossing_roads_no_blocks() {
        let roads = vec![
            road_poly(&[(-50.0, 0.0), (50.0, 0.0)], 17.5),
            road_poly(&[(0.0, -50.0), (0.0, 50.0)], 17.5),
        ];
        assert!(blocks(&roads).is_empty());
    }

    // ---- faces + blocks -------------------------------------------------

    #[test]
    fn square_loop_one_block_mitred_area() {
        let roads = vec![
            road_poly(&[(0.0, 0.0), (100.0, 0.0)], 17.5),
            road_poly(&[(100.0, 0.0), (100.0, 100.0)], 17.5),
            road_poly(&[(100.0, 100.0), (0.0, 100.0)], 17.5),
            road_poly(&[(0.0, 100.0), (0.0, 0.0)], 17.5),
        ];
        let b = blocks(&roads);
        assert_eq!(b.len(), 1, "expected one block: {:?}", b);
        assert_eq!(b[0]["id"], "b1");
        assert!(b[0].get("holes").is_none());
        let poly = ring_of(&b[0]["polygon"]);
        assert_eq!(poly.len(), 4);
        let area = b[0]["area_m2"].as_f64().unwrap();
        // Mitred inner corners: side 100 - 17.5 = 82.5 -> 6806.25 m^2.
        assert!((area - 6806.25).abs() < 1e-9, "area {}", area);
        assert!((shoelace(&poly) - 6806.25).abs() < 1e-9);
        assert!(shoelace(&poly) > 0.0, "polygon must be CCW");
        // Inner square [8.75, 91.25]^2.
        for p in &poly {
            assert!((p[0] - 8.75).abs() < 1e-9 || (p[0] - 91.25).abs() < 1e-9);
            assert!((p[1] - 8.75).abs() < 1e-9 || (p[1] - 91.25).abs() < 1e-9);
        }
        assert!(ring_is_simple(&poly));
    }

    #[test]
    fn two_adjacent_blocks_sorted_left_to_right() {
        // 100 x 50 rectangle with a middle vertical road at x = 50, width 10.
        let roads = vec![
            road_poly(&[(0.0, 0.0), (100.0, 0.0)], 10.0),
            road_poly(&[(100.0, 0.0), (100.0, 50.0)], 10.0),
            road_poly(&[(100.0, 50.0), (0.0, 50.0)], 10.0),
            road_poly(&[(0.0, 50.0), (0.0, 0.0)], 10.0),
            road_poly(&[(50.0, 0.0), (50.0, 50.0)], 10.0),
        ];
        let b = blocks(&roads);
        assert_eq!(b.len(), 2, "expected two blocks: {:?}", b);
        assert_eq!(b[0]["id"], "b1");
        assert_eq!(b[1]["id"], "b2");
        for blk in &b {
            let poly = ring_of(&blk["polygon"]);
            let area = blk["area_m2"].as_f64().unwrap();
            // 40 x 40 inner rectangles.
            assert!((area - 1600.0).abs() < 1e-9, "area {}", area);
            assert!((shoelace(&poly) - 1600.0).abs() < 1e-9);
        }
        let p1 = ring_of(&b[0]["polygon"]);
        let p2 = ring_of(&b[1]["polygon"]);
        let xs1: Vec<f64> = p1.iter().map(|p| p[0]).collect();
        let xs2: Vec<f64> = p2.iter().map(|p| p[0]).collect();
        assert!(xs1.iter().cloned().fold(f64::INFINITY, f64::min) == 5.0);
        assert!(xs1.iter().cloned().fold(f64::NEG_INFINITY, f64::max) == 45.0);
        assert!(xs2.iter().cloned().fold(f64::INFINITY, f64::min) == 55.0);
        assert!(xs2.iter().cloned().fold(f64::NEG_INFINITY, f64::max) == 95.0);
        // b1 centroid x (25) < b2 centroid x (75): sorted by x.
        assert!(polygon_centroid(&p1)[0] < polygon_centroid(&p2)[0]);
    }

    #[test]
    fn two_adjacent_blocks_sorted_bottom_to_top() {
        // 50 x 100 rectangle with a horizontal middle road at z = 50: sorting by
        // centroid x (equal) then z puts the lower block first.
        let roads = vec![
            road_poly(&[(0.0, 0.0), (50.0, 0.0)], 10.0),
            road_poly(&[(50.0, 0.0), (50.0, 100.0)], 10.0),
            road_poly(&[(50.0, 100.0), (0.0, 100.0)], 10.0),
            road_poly(&[(0.0, 100.0), (0.0, 0.0)], 10.0),
            road_poly(&[(0.0, 50.0), (50.0, 50.0)], 10.0),
        ];
        let b = blocks(&roads);
        assert_eq!(b.len(), 2);
        let c1 = polygon_centroid(&ring_of(&b[0]["polygon"]));
        let c2 = polygon_centroid(&ring_of(&b[1]["polygon"]));
        assert!((c1[0] - c2[0]).abs() < 1e-9);
        assert!(c1[1] < c2[1], "expected lower block first: {:?} {:?}", c1, c2);
    }

    #[test]
    fn dangling_dead_end_road_adds_no_block() {
        let square = vec![
            road_poly(&[(0.0, 0.0), (100.0, 0.0)], 17.5),
            road_poly(&[(100.0, 0.0), (100.0, 100.0)], 17.5),
            road_poly(&[(100.0, 100.0), (0.0, 100.0)], 17.5),
            road_poly(&[(0.0, 100.0), (0.0, 0.0)], 17.5),
        ];
        let base = blocks(&square);
        // Attached at a corner and pointing outwards.
        let mut with_dead = square.clone();
        with_dead.push(road_poly(&[(0.0, 0.0), (-40.0, 0.0)], 17.5));
        assert_eq!(blocks(&with_dead), base);
        // Attached at the midpoint of a side (T junction) and pointing outwards.
        let mut with_dead2 = square.clone();
        with_dead2.push(road_poly(&[(50.0, 0.0), (50.0, -40.0)], 17.5));
        assert_eq!(blocks(&with_dead2), base);
        // Dead-end poking into the block interior: still one block (notched).
        let mut with_inner = square.clone();
        with_inner.push(road_poly(&[(0.0, 0.0), (30.0, 30.0)], 5.0));
        let b = blocks(&with_inner);
        assert_eq!(b.len(), 1);
        let area = b[0]["area_m2"].as_f64().unwrap();
        assert!(area < 6806.25 && area > 6000.0, "area {}", area);
    }

    #[test]
    fn stroke_width_rect_and_mitred_l_shape() {
        // Single horizontal segment, width 10, square caps: the 100 m centreline
        // is extended by half a width (5 m) at both ends -> 110 x 10 rectangle.
        let mut pieces = Vec::new();
        stroke_pieces(&[[0.0, 0.0], [100.0, 0.0]], 10.0, &mut pieces);
        assert_eq!(pieces.len(), 1);
        let shapes = overlay(&pieces, &[], OverlayRule::Subject, FillRule::NonZero).unwrap();
        assert_eq!(shapes.len(), 1);
        assert_eq!(shapes[0][0].len(), 4);
        assert!((shoelace(&shapes[0][0]).abs() - 1100.0).abs() < 1e-6);
        for p in &shapes[0][0] {
            assert!((p[0] + 5.0).abs() < 1e-9 || (p[0] - 105.0).abs() < 1e-9, "{:?}", p);
            assert!((p[1] - 5.0).abs() < 1e-9 || (p[1] + 5.0).abs() < 1e-9, "{:?}", p);
        }
        // L shape with a mitred outer corner and square caps:
        // x in [-5, 105], z in [-5, 105]; union of the two 110 x 10 rectangles
        // (overlap 10 x 10) plus the mitred outer corner at (105, -5), which is
        // already covered by the extended first rectangle: 1100 + 1100 - 100 = 2100.
        let mut pieces = Vec::new();
        stroke_pieces(&[[0.0, 0.0], [100.0, 0.0], [100.0, 100.0]], 10.0, &mut pieces);
        assert_eq!(pieces.len(), 3, "two rectangles + one join wedge");
        let shapes = overlay(&pieces, &[], OverlayRule::Subject, FillRule::NonZero).unwrap();
        let total: f64 = shapes
            .iter()
            .map(|s| shoelace(&s[0]).abs() - s[1..].iter().map(|h| shoelace(h).abs()).sum::<f64>())
            .sum();
        assert!((total - 2100.0).abs() < 1e-6, "L stroke area {}", total);
        let all: Vec<Pt> = shapes.iter().flat_map(|s| s[0].clone()).collect();
        let max_x = all.iter().map(|p| p[0]).fold(f64::NEG_INFINITY, f64::max);
        let min_x = all.iter().map(|p| p[0]).fold(f64::INFINITY, f64::min);
        let max_z = all.iter().map(|p| p[1]).fold(f64::NEG_INFINITY, f64::max);
        let min_z = all.iter().map(|p| p[1]).fold(f64::INFINITY, f64::min);
        // Mitred outer corner reaches (105, -5); inner corner stays at (95, 5).
        assert!((max_x - 105.0).abs() < 1e-6, "max_x {}", max_x);
        assert!((min_x + 5.0).abs() < 1e-6, "min_x {}", min_x);
        assert!((max_z - 105.0).abs() < 1e-6, "max_z {}", max_z);
        assert!((min_z + 5.0).abs() < 1e-6, "min_z {}", min_z);
        // Inner corner of the L: a point just inside the elbow must be stroke.
        assert!(shapes.iter().any(|s| point_strictly_in_ring([95.5, 5.5], &s[0])));
        // A point outside the outer mitre corner (103, -3 is inside; 104,-4 is
        // on the square corner) - the far corner region (106, -6) is outside.
        assert!(!shapes.iter().any(|s| point_strictly_in_ring([106.0, -6.0], &s[0])));
        // Zero width -> no stroke.
        let mut pieces = Vec::new();
        stroke_pieces(&[[0.0, 0.0], [10.0, 0.0]], 0.0, &mut pieces);
        assert!(pieces.is_empty());
    }

    #[test]
    fn arc_stroke_area_close_to_length_times_width() {
        let pts = arc_points([0.0, 0.0], 80.0, -30.0, 60.0).unwrap();
        let mut pieces = Vec::new();
        stroke_pieces(&pts, 27.6, &mut pieces);
        let shapes = overlay(&pieces, &[], OverlayRule::Subject, FillRule::NonZero).unwrap();
        let total: f64 = shapes
            .iter()
            .map(|s| shoelace(&s[0]).abs() - s[1..].iter().map(|h| shoelace(h).abs()).sum::<f64>())
            .sum();
        let mut len = 0.0;
        for w in pts.windows(2) {
            len += dist(w[0], w[1]);
        }
        // Square caps add half a width past each end: (length + width) * width.
        let expected = (len + 27.6) * 27.6;
        let rel = (total - expected).abs() / expected;
        assert!(rel < 0.005, "arc stroke area {} vs {} (rel {})", total, expected, rel);
    }

    #[test]
    fn nested_disconnected_loop_yields_hole_and_island_blocks() {
        // 200 x 200 outer square (width 10, half 5) plus a disconnected 40 x 40
        // closed loop road 80..120 (width 10, half 5) inside it.
        let roads = vec![
            road_poly(&[(0.0, 0.0), (200.0, 0.0)], 10.0),
            road_poly(&[(200.0, 0.0), (200.0, 200.0)], 10.0),
            road_poly(&[(200.0, 200.0), (0.0, 200.0)], 10.0),
            road_poly(&[(0.0, 200.0), (0.0, 0.0)], 10.0),
            road_poly(&[(80.0, 80.0), (120.0, 80.0)], 10.0),
            road_poly(&[(120.0, 80.0), (120.0, 120.0)], 10.0),
            road_poly(&[(120.0, 120.0), (80.0, 120.0)], 10.0),
            road_poly(&[(80.0, 120.0), (80.0, 80.0)], 10.0),
        ];
        let b = blocks(&roads);
        assert_eq!(b.len(), 2, "expected ring-hole block + island: {:?}", b);
        // Both centroids are (100,100): tie-break by area -> island (900) first.
        assert_eq!(b[0]["id"], "b1");
        assert_eq!(b[1]["id"], "b2");
        let a1 = b[0]["area_m2"].as_f64().unwrap();
        let a2 = b[1]["area_m2"].as_f64().unwrap();
        assert!((a1 - 900.0).abs() < 1e-9, "island area {}", a1);
        assert!(b[0].get("holes").is_none());
        let p1 = ring_of(&b[0]["polygon"]);
        assert_eq!(p1.len(), 4);
        for p in &p1 {
            assert!((p[0] - 85.0).abs() < 1e-9 || (p[0] - 115.0).abs() < 1e-9);
            assert!((p[1] - 85.0).abs() < 1e-9 || (p[1] - 115.0).abs() < 1e-9);
        }
        // Enclosing block: outer [5,195]^2 (190^2 = 36100) minus hole [75,125]^2 (2500).
        assert!((a2 - 33600.0).abs() < 1e-9, "ring block area {}", a2);
        let p2 = ring_of(&b[1]["polygon"]);
        assert_eq!(p2.len(), 4);
        assert!(ring_is_simple(&p2));
        assert!((shoelace(&p2) - 36100.0).abs() < 1e-9, "outer shoelace {}", shoelace(&p2));
        let holes = b[1]["holes"].as_array().expect("enclosing block must carry holes");
        assert_eq!(holes.len(), 1);
        let h = ring_of(&holes[0]);
        assert_eq!(h.len(), 4);
        assert!(ring_is_simple(&h));
        let hsh = shoelace(&h);
        // Holes are clockwise (negative shoelace), open rings.
        assert!(hsh < 0.0, "hole must be CW, shoelace {}", hsh);
        assert!((hsh + 2500.0).abs() < 1e-9, "hole shoelace {}", hsh);
        assert_ne!(h.first(), h.last());
        assert!((a2 - (shoelace(&p2).abs() - shoelace(&h).abs())).abs() < 0.001);
        // Block areas total the unstroked area of the 200x200 square:
        // 190^2 - (50^2 - 30^2) = 36100 - 1600 = 34500.
        assert!((a1 + a2 - 34500.0).abs() < 1e-9);
    }

    #[test]
    fn connected_inner_loop_via_bridge_does_not_duplicate_blocks() {
        // Same 200 x 200 square and 40 x 40 inner loop, but connected to the
        // outer square by a bridge road from (0,100) to (80,100).
        let roads = vec![
            road_poly(&[(0.0, 0.0), (200.0, 0.0)], 10.0),
            road_poly(&[(200.0, 0.0), (200.0, 200.0)], 10.0),
            road_poly(&[(200.0, 200.0), (0.0, 200.0)], 10.0),
            road_poly(&[(0.0, 200.0), (0.0, 0.0)], 10.0),
            road_poly(&[(80.0, 80.0), (120.0, 80.0)], 10.0),
            road_poly(&[(120.0, 80.0), (120.0, 120.0)], 10.0),
            road_poly(&[(120.0, 120.0), (80.0, 120.0)], 10.0),
            road_poly(&[(80.0, 120.0), (80.0, 80.0)], 10.0),
            road_poly(&[(0.0, 100.0), (80.0, 100.0)], 10.0),
        ];
        let b = blocks(&roads);
        assert_eq!(b.len(), 2, "bridge-connected loop must give 2 blocks, not duplicates: {:?}", b);
        for blk in &b {
            let poly = ring_of(&blk["polygon"]);
            assert!(ring_is_simple(&poly));
            let sh = shoelace(&poly);
            assert!(sh > 0.0);
            let harea: f64 = blk
                .get("holes")
                .and_then(|h| h.as_array())
                .map(|hs| hs.iter().map(|h| shoelace(&ring_of(h)).abs()).sum())
                .unwrap_or(0.0);
            let area = blk["area_m2"].as_f64().unwrap();
            assert!((area - (sh - harea)).abs() < 0.001);
        }
        let total: f64 = b.iter().map(|blk| blk["area_m2"].as_f64().unwrap()).sum();
        // 190^2 minus inner ring stroke (50^2 - 30^2 = 1600) minus the bridge
        // stroke inside the block region (5..85 x 95..105 minus overlaps):
        // the bridge spans from x=5 to x=75 on the inside (70 x 10 = 700).
        assert!((total - (36100.0 - 1600.0 - 700.0)).abs() < 0.01, "total area {}", total);
    }

    #[test]
    fn full_circle_arc_closes_on_itself_and_yields_inner_block() {
        // One arc road, r = 30, sweep 360 deg, width 10: its centreline closes
        // into a 55-gon loop; the block is the inscribed inner offset polygon
        // (apothem ~ 30*cos(step/2) - 5 ~ 24.95), area ~ 1958 m^2 (~pi*25^2 - 0.3%).
        let roads = vec![road_arc((10.0, -20.0), 30.0, 0.0, 360.0, 10.0)];
        let b = blocks(&roads);
        assert_eq!(b.len(), 1, "closed arc loop must give one block: {:?}", b);
        assert!(b[0].get("holes").is_none());
        let poly = ring_of(&b[0]["polygon"]);
        assert_eq!(poly.len(), 55);
        assert!(ring_is_simple(&poly));
        let sh = shoelace(&poly);
        assert!(sh > 0.0);
        let area = b[0]["area_m2"].as_f64().unwrap();
        assert!((area - sh).abs() < 0.001);
        let expected = std::f64::consts::PI * 25.0 * 25.0;
        assert!((area - expected).abs() / expected < 0.01, "circle block area {} vs {}", area, expected);
        // Every vertex sits close to the inner offset radius ~24.98 around (10,-20).
        for p in &poly {
            let r = ((p[0] - 10.0).powi(2) + (p[1] + 20.0).powi(2)).sqrt();
            assert!((r - 24.98).abs() < 0.1, "vertex radius {}", r);
        }
    }

    #[test]
    fn demo_network_direct_one_block_frontage_on_radius() {
        let c = 80.0 * (-30.0_f64).to_radians().cos();
        let roads = vec![
            road_arc((0.0, 0.0), 80.0, -30.0, 60.0, 27.6),
            road_arc((0.0, 0.0), 80.0, 30.0, 60.0, 27.6),
            road_poly(&[(c, -40.0), (0.0, 0.0)], 17.5),
            road_poly(&[(0.0, 80.0), (0.0, 0.0)], 17.5),
        ];
        let b = blocks(&roads);
        assert_eq!(b.len(), 1, "expected exactly one demo block: {:?}", b);
        assert_eq!(b[0]["id"], "b1");
        assert!(b[0].get("holes").is_none(), "demo block must have no holes");
        let poly = ring_of(&b[0]["polygon"]);
        let area = b[0]["area_m2"].as_f64().unwrap();
        let sh = shoelace(&poly);
        assert!((area - sh).abs() < 0.001, "area {} vs shoelace {}", area, sh);
        assert!(sh > 0.0);
        assert!(ring_is_simple(&poly));
        let mut frontage = 0;
        let mut min_r = f64::INFINITY;
        let mut max_r = 0.0_f64;
        for p in &poly {
            let r = (p[0] * p[0] + p[1] * p[1]).sqrt();
            min_r = min_r.min(r);
            max_r = max_r.max(r);
            if r > 40.0 {
                assert!((r - 66.2).abs() <= 0.1, "frontage radius {} at {:?}", r, p);
                frontage += 1;
            }
        }
        assert!(frontage >= 20, "frontage vertices {}", frontage);
        assert!(min_r > 8.75, "min radius {}", min_r);
        for deg in [0.0_f64, 30.0, 60.0, 75.0] {
            let a = deg.to_radians();
            let inside = point_in_ring([65.7 * a.cos(), 65.7 * a.sin()], &poly);
            let outside = point_in_ring([66.7 * a.cos(), 66.7 * a.sin()], &poly);
            assert!(inside, "r=65.7 at {} deg must be inside", deg);
            assert!(!outside, "r=66.7 at {} deg must be outside", deg);
        }
        // Changing the road level (width unchanged) does not change blocks.
        let mut levels = roads.clone();
        levels[0]["level"] = json!("small");
        levels[1]["level"] = json!("small");
        levels[2]["level"] = json!("large");
        levels[3]["level"] = json!("medium");
        assert_eq!(blocks(&levels), b);
        // Deterministic across calls.
        assert_eq!(blocks(&roads), b);
    }
}
