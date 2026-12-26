//! State-driven tests for derived `blocks` (D2): the block faces are computed
//! from the canonical `roads` array on every `dump_json`, on the same command
//! path as the UI/demo scripts.

use serde_json::{json, Value};
use sim_core::State;

type Pt = [f64; 2];

fn ok(state: &mut State, cmd: Value) -> Value {
    let reply = state.dispatch(&cmd.to_string());
    let v: Value = serde_json::from_str(&reply).unwrap_or_else(|e| panic!("bad reply JSON {}: {}", e, reply));
    assert_eq!(v["ok"], true, "expected ok for {}: {}", cmd, reply);
    v["result"].clone()
}

fn dump_value(state: &State) -> Value {
    serde_json::from_str(&state.dump_json("")).expect("dump_json must be valid JSON")
}

fn dump_blocks(state: &State) -> Vec<Value> {
    dump_value(state)["blocks"]
        .as_array()
        .expect("dump must carry a blocks array")
        .clone()
}

fn ring_of(v: &Value) -> Vec<Pt> {
    v.as_array()
        .expect("ring must be an array")
        .iter()
        .map(|p| {
            let q = p.as_array().expect("point must be an array");
            assert_eq!(q.len(), 2);
            [
                q[0].as_f64().expect("x must be a number"),
                q[1].as_f64().expect("z must be a number"),
            ]
        })
        .collect()
}

fn shoelace(poly: &[Pt]) -> f64 {
    let n = poly.len();
    if n < 3 {
        return 0.0;
    }
    let mut s = 0.0;
    for i in 0..n {
        let a = poly[i];
        let b = poly[(i + 1) % n];
        s += a[0] * b[1] - b[0] * a[1];
    }
    0.5 * s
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

/// Exact simplicity on mm coordinates: distinct vertices and no two
/// non-adjacent edges intersect or touch.
fn ring_is_simple(poly: &[Pt]) -> bool {
    let n = poly.len();
    if n < 3 {
        return false;
    }
    let mm: Vec<(i64, i64)> = poly.iter().map(|&p| to_mm(p)).collect();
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

/// Ray casting; boundary is not expected for the 0.5 m sample offsets.
fn point_in_polygon(p: Pt, poly: &[Pt]) -> bool {
    let n = poly.len();
    let mut inside = false;
    for i in 0..n {
        let a = poly[i];
        let b = poly[(i + 1) % n];
        if (a[1] > p[1]) != (b[1] > p[1]) {
            let x = a[0] + (p[1] - a[1]) * (b[0] - a[0]) / (b[1] - a[1]);
            if p[0] < x {
                inside = !inside;
            }
        }
    }
    inside
}

/// Build the D2.5 demo network exactly like `scripts/p0_2_demo.json`:
/// project "Riverside first block", two `arterial_4` arcs (centre [0,0],
/// radius 80, -30..30 and 30..90), two `street_2` side streets from each
/// arc end radially inward to the centre.
fn build_demo(state: &mut State) {
    ok(state, json!({"cmd": "project.create", "name": "Riverside first block"}));
    ok(state, json!({"cmd": "road.preset", "preset": "arterial_4"}));
    ok(
        state,
        json!({"cmd": "road.place", "arc": {"center": [0.0, 0.0], "radius": 80.0, "start_deg": -30.0, "sweep_deg": 60.0}}),
    );
    ok(
        state,
        json!({"cmd": "road.place", "arc": {"center": [0.0, 0.0], "radius": 80.0, "start_deg": 30.0, "sweep_deg": 60.0}}),
    );
    ok(state, json!({"cmd": "road.preset", "preset": "street_2"}));
    ok(
        state,
        json!({"cmd": "road.place", "points": [[69.28203230275509, -40.0], [0.0, 0.0]]}),
    );
    ok(
        state,
        json!({"cmd": "road.place", "points": [[0.0, 80.0], [0.0, 0.0]]}),
    );
}

#[test]
fn demo_network_one_block_frontage_and_samples() {
    let mut s = State::default();
    build_demo(&mut s);

    let dump = s.dump_json("");
    assert!(dump.starts_with("{\"blocks\":"), "dump not canonical / blocks not first: {}", &dump[..60]);
    let v = dump_value(&s);
    let roads = v["roads"].as_array().expect("roads array");
    assert_eq!(roads.len(), 4, "demo has 4 roads");

    let blocks = v["blocks"].as_array().expect("blocks array").clone();
    assert_eq!(blocks.len(), 1, "demo must yield exactly one block: {:?}", blocks);
    let b = &blocks[0];
    assert_eq!(b["id"], "b1");
    assert!(b.get("holes").is_none(), "demo block must not carry a holes key: {:?}", b);
    assert!(b["area_m2"].is_number());

    let poly = ring_of(&b["polygon"]);
    assert!(poly.len() >= 20, "expected many curved frontage vertices, got {}", poly.len());
    // Open ring: first point not repeated.
    assert_ne!(poly.first(), poly.last(), "polygon must be open");
    // CCW: positive shoelace.
    let sh = shoelace(&poly);
    assert!(sh > 0.0, "polygon must be CCW, shoelace {}", sh);
    // Simple: no self-intersections / non-adjacent touches.
    assert!(ring_is_simple(&poly), "demo block polygon is not simple");
    // Every vertex is rounded to mm.
    for p in &poly {
        for c in p {
            assert!((c * 1000.0 - (c * 1000.0).round()).abs() < 1e-6, "vertex not mm-rounded: {:?}", p);
        }
    }

    let area = b["area_m2"].as_f64().unwrap();
    assert!(
        (area - sh).abs() <= 0.01 * sh.abs(),
        "area_m2 {} != shoelace {} within 1%",
        area,
        sh
    );
    assert!((area - sh).abs() < 0.001, "area_m2 {} vs shoelace {}", area, sh);
    assert!((area * 1000.0 - (area * 1000.0).round()).abs() < 1e-6, "area_m2 not mm-rounded: {}", area);

    // Curved frontage: every vertex with polar radius > 40 m lies within 0.1 m
    // of the inner arc edge radius 80 - 27.6/2 = 66.2, and there are >= 20.
    let mut frontage = 0usize;
    let mut min_r = f64::INFINITY;
    let mut max_r = 0.0_f64;
    let mut max_dev = 0.0_f64;
    for p in &poly {
        let r = (p[0] * p[0] + p[1] * p[1]).sqrt();
        min_r = min_r.min(r);
        max_r = max_r.max(r);
        if r > 40.0 {
            let dev = (r - 66.2).abs();
            max_dev = max_dev.max(dev);
            assert!(dev <= 0.1, "frontage vertex {:?} radius {} not within 0.1 of 66.2", p, r);
            frontage += 1;
        }
    }
    assert!(frontage >= 20, "frontage vertex count {} < 20", frontage);
    // The side streets carve the sector: the block never reaches closer than
    // the side-street half widths (8.75 m) to the arc centre.
    assert!(min_r > 8.75, "min radius {} <= 8.75", min_r);

    // Sample points 0.5 m inside / outside the inner arc edge at 4 angles.
    for &deg in &[0.0_f64, 30.0, 60.0, 75.0] {
        let a = deg.to_radians();
        let inside_pt = [65.7 * a.cos(), 65.7 * a.sin()];
        let outside_pt = [66.7 * a.cos(), 66.7 * a.sin()];
        assert!(
            point_in_polygon(inside_pt, &poly),
            "sample r=65.7 at {} deg must be inside the block",
            deg
        );
        assert!(
            !point_in_polygon(outside_pt, &poly),
            "sample r=66.7 at {} deg must be outside the block",
            deg
        );
    }

    println!(
        "DEMO block: count=1 id=b1 area_m2={} shoelace={} vertices={} frontage_vertices(r>40)={} min_radius={:.6} max_radius={:.6} max_frontage_dev={:.6} holes=0",
        area,
        sh,
        poly.len(),
        frontage,
        min_r,
        max_r,
        max_dev
    );
}

#[test]
fn demo_blocks_invariant_to_level_and_deterministic() {
    let mut s = State::default();
    build_demo(&mut s);
    let before_blocks = dump_blocks(&s);
    assert_eq!(before_blocks.len(), 1);
    // Dumping twice gives identical blocks (and identical dump bytes).
    let d1 = s.dump_json("");
    let d2 = s.dump_json("");
    assert_eq!(d1, d2, "two dumps must be byte-identical");
    assert_eq!(dump_blocks(&s), before_blocks);

    // Changing the arterial level (width unchanged) does not change blocks.
    let r1 = ok(&mut s, json!({"cmd": "road.set_level", "id": "r1", "level": "small"}));
    assert_eq!(r1["level"], "small");
    assert_eq!(r1["width_m"], 27.6, "level change must not change width_m");
    let r2 = ok(&mut s, json!({"cmd": "road.set_level", "id": "r2", "level": "medium"}));
    assert_eq!(r2["width_m"], 27.6);
    assert_eq!(dump_blocks(&s), before_blocks, "level change altered blocks");
    // The canonical dump itself does change (level + forecast), but the blocks
    // prefix is byte-identical.
    let d3 = s.dump_json("");
    let blocks_prefix = d1.split(",\"budget\":").next().unwrap();
    assert!(d3.starts_with(blocks_prefix), "blocks serialization changed after level change");

    // Changing the side-street level also leaves blocks untouched.
    let r3 = ok(&mut s, json!({"cmd": "road.set_level", "id": "r3", "level": "large"}));
    assert_eq!(r3["width_m"], 17.5);
    assert_eq!(dump_blocks(&s), before_blocks);
}

#[test]
fn demo_deleting_side_street_removes_block() {
    let mut s = State::default();
    build_demo(&mut s);
    assert_eq!(dump_blocks(&s).len(), 1);

    // Delete side street r3: the loop is open -> no bounded face -> 0 blocks.
    ok(&mut s, json!({"cmd": "road.delete", "id": "r3"}));
    let v = dump_value(&s);
    assert_eq!(v["roads"].as_array().unwrap().len(), 3);
    let blocks = v["blocks"].as_array().unwrap().clone();
    assert!(blocks.is_empty(), "expected 0 blocks after deleting r3, got {:?}", blocks);
    let dump = s.dump_json("");
    assert!(dump.starts_with("{\"blocks\":[],"), "blocks must serialize as []: {}", &dump[..40]);

    // Delete the other side street as well: still 0 blocks.
    ok(&mut s, json!({"cmd": "road.delete", "id": "r4"}));
    assert!(dump_blocks(&s).is_empty());

    // Restoring both side streets closes the loop and brings the block back.
    ok(&mut s, json!({"cmd": "road.preset", "preset": "street_2"}));
    ok(&mut s, json!({"cmd": "road.place", "points": [[69.28203230275509, -40.0], [0.0, 0.0]]}));
    assert!(dump_blocks(&s).is_empty(), "one side street alone is still an open loop");
    ok(&mut s, json!({"cmd": "road.place", "points": [[0.0, 80.0], [0.0, 0.0]]}));
    let blocks = dump_blocks(&s);
    assert_eq!(blocks.len(), 1);
    assert_eq!(blocks[0]["area_m2"], 3474.096);
}

#[test]
fn square_polyline_network_one_block_mitred_area() {
    let mut s = State::default();
    // Default preset is "custom": width 17.5 m (2x3.25 car + 2x2.5 sidewalk + 2x3.0 reserve).
    ok(
        &mut s,
        json!({"cmd": "road.place", "points": [[0.0, 0.0], [100.0, 0.0]]}),
    );
    ok(
        &mut s,
        json!({"cmd": "road.place", "points": [[100.0, 0.0], [100.0, 100.0]]}),
    );
    ok(
        &mut s,
        json!({"cmd": "road.place", "points": [[100.0, 100.0], [0.0, 100.0]]}),
    );
    ok(
        &mut s,
        json!({"cmd": "road.place", "points": [[0.0, 100.0], [0.0, 0.0]]}),
    );
    let v = dump_value(&s);
    assert_eq!(v["roads"].as_array().unwrap().len(), 4);
    for r in v["roads"].as_array().unwrap() {
        assert_eq!(r["width_m"], 17.5, "custom preset width must follow the formula: {}", r);
    }
    let blocks = v["blocks"].as_array().unwrap().clone();
    assert_eq!(blocks.len(), 1, "100x100 square loop must yield one block: {:?}", blocks);
    let b = &blocks[0];
    assert_eq!(b["id"], "b1");
    assert!(b.get("holes").is_none());
    let poly = ring_of(&b["polygon"]);
    assert_eq!(poly.len(), 4, "mitred inner square has 4 vertices: {:?}", poly);
    assert_ne!(poly.first(), poly.last());
    assert!(ring_is_simple(&poly));
    let sh = shoelace(&poly);
    // Centreline side 100, half-width 8.75 on both sides: inner square side
    // 100 - 17.5 = 82.5 -> area 82.5^2 = 6806.25 m^2 (mitred right-angle corners).
    assert!((sh - 6806.25).abs() < 1e-9, "inner square area {} != 6806.25", sh);
    let area = b["area_m2"].as_f64().unwrap();
    assert!((area - 6806.25).abs() < 1e-9, "area_m2 {} != 6806.25", area);
    // Vertices are exactly the inner square [8.75, 91.25]^2.
    for p in &poly {
        assert!((p[0] - 8.75).abs() < 1e-9 || (p[0] - 91.25).abs() < 1e-9, "{}", p[0]);
        assert!((p[1] - 8.75).abs() < 1e-9 || (p[1] - 91.25).abs() < 1e-9, "{}", p[1]);
    }
    println!(
        "SQUARE block: count=1 id=b1 area_m2={} shoelace={} vertices={}",
        area,
        sh,
        poly.len()
    );

    // A dangling dead-end road attached to a corner must not add a block.
    ok(
        &mut s,
        json!({"cmd": "road.place", "points": [[0.0, 0.0], [-60.0, 0.0]]}),
    );
    assert_eq!(dump_blocks(&s), blocks, "dead-end road changed the blocks");

    // Deleting the dead-end road leaves the same block.
    ok(&mut s, json!({"cmd": "road.delete", "id": "r5"}));
    assert_eq!(dump_blocks(&s), blocks);
}

#[test]
fn open_roads_crossing_without_loop_yield_no_blocks() {
    let mut s = State::default();
    ok(
        &mut s,
        json!({"cmd": "road.place", "points": [[-60.0, 0.0], [60.0, 0.0]]}),
    );
    ok(
        &mut s,
        json!({"cmd": "road.place", "points": [[0.0, -60.0], [0.0, 60.0]]}),
    );
    let v = dump_value(&s);
    assert_eq!(v["roads"].as_array().unwrap().len(), 2);
    assert_eq!(v["blocks"], json!([]), "an open X has no bounded face");
}

#[test]
fn two_adjacent_blocks_via_state_sorted_and_numbered() {
    let mut s = State::default();
    // 100 x 50 m rectangle with a middle vertical road at x = 50; all roads use
    // the default custom preset (width 17.5 m).
    ok(&mut s, json!({"cmd": "road.place", "points": [[0.0, 0.0], [100.0, 0.0]]}));
    ok(&mut s, json!({"cmd": "road.place", "points": [[100.0, 0.0], [100.0, 50.0]]}));
    ok(&mut s, json!({"cmd": "road.place", "points": [[100.0, 50.0], [0.0, 50.0]]}));
    ok(&mut s, json!({"cmd": "road.place", "points": [[0.0, 50.0], [0.0, 0.0]]}));
    ok(&mut s, json!({"cmd": "road.place", "points": [[50.0, 0.0], [50.0, 50.0]]}));

    let blocks = dump_blocks(&s);
    assert_eq!(blocks.len(), 2, "expected two blocks: {:?}", blocks);
    assert_eq!(blocks[0]["id"], "b1");
    assert_eq!(blocks[1]["id"], "b2");
    // Inner region: x 8.75..91.25, z 8.75..41.25; middle stroke x 41.25..58.75.
    // Two 32.5 x 32.5 m blocks -> 1056.25 m^2 each.
    for blk in &blocks {
        assert!(blk.get("holes").is_none());
        let poly = ring_of(&blk["polygon"]);
        assert_eq!(poly.len(), 4, "polygon {:?}", poly);
        assert!(ring_is_simple(&poly));
        let sh = shoelace(&poly);
        assert!(sh > 0.0, "CCW required");
        assert!((sh - 1056.25).abs() < 1e-9, "shoelace {} != 1056.25", sh);
        let area = blk["area_m2"].as_f64().unwrap();
        assert!((area - 1056.25).abs() < 1e-9, "area_m2 {} != 1056.25", area);
    }
    let p1 = ring_of(&blocks[0]["polygon"]);
    let p2 = ring_of(&blocks[1]["polygon"]);
    let xs1: Vec<f64> = p1.iter().map(|p| p[0]).collect();
    let xs2: Vec<f64> = p2.iter().map(|p| p[0]).collect();
    assert_eq!(xs1.iter().cloned().fold(f64::INFINITY, f64::min), 8.75);
    assert_eq!(xs1.iter().cloned().fold(f64::NEG_INFINITY, f64::max), 41.25);
    assert_eq!(xs2.iter().cloned().fold(f64::INFINITY, f64::min), 58.75);
    assert_eq!(xs2.iter().cloned().fold(f64::NEG_INFINITY, f64::max), 91.25);
    println!(
        "GRID blocks: count=2 b1.area_m2={} b2.area_m2={} (b1 x-range 8.75..41.25, b2 x-range 58.75..91.25)",
        blocks[0]["area_m2"], blocks[1]["area_m2"]
    );
}

#[test]
fn blocks_are_derived_not_saved() {
    let mut s = State::default();
    build_demo(&mut s);
    let path = std::env::temp_dir().join(format!("sim_blocks_test_{}.osim", std::process::id()));
    let path_s = path.to_string_lossy().into_owned();
    ok(&mut s, json!({"cmd": "save", "path": path_s}));
    let text = std::fs::read_to_string(&path).unwrap();
    assert!(!text.contains("\"blocks\""), "blocks must not be stored in the save state");
    // Loading recomputes the same derived blocks.
    let mut s2 = State::default();
    ok(&mut s2, json!({"cmd": "load", "path": path_s}));
    let _ = std::fs::remove_file(&path);
    assert_eq!(dump_blocks(&s2), dump_blocks(&s));
    assert_eq!(s2.dump_json(""), s.dump_json(""));
}
