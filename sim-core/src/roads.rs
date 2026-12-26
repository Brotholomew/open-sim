//! Road records, lane configuration, centrelines and informational forecasts (P0.2).
//!
//! Everything here is pure data/geometry/arithmetic: `lib.rs` owns the state,
//! command dispatch, history and persistence. Derived fields (`width_m`,
//! `trees.count`, `forecast` on roads and projects) are never stored; they are
//! recomputed from the primary fields whenever a record is serialised.

use serde_json::{Map, Number, Value};
use std::collections::HashSet;

// ---------------------------------------------------------------------------
// Numeric / JSON helpers
// ---------------------------------------------------------------------------

/// Round to millimetres (3 decimal places); normalises `-0.0` to `0.0`.
pub fn round3(x: f64) -> f64 {
    let r = (x * 1000.0).round() / 1000.0;
    if r == 0.0 {
        0.0
    } else {
        r
    }
}

fn fnum(x: f64) -> Value {
    if x.is_finite() {
        Number::from_f64(x).map(Value::Number).unwrap_or(Value::Null)
    } else {
        Value::Null
    }
}

fn inum(x: i64) -> Value {
    Value::Number(Number::from(x))
}

/// Object with keys inserted in sorted order (canonical regardless of whether
/// serde_json's `preserve_order` feature is enabled elsewhere).
fn obj(entries: Vec<(&str, Value)>) -> Value {
    let mut items: Vec<(String, Value)> = entries
        .into_iter()
        .map(|(k, v)| (k.to_string(), v))
        .collect();
    items.sort_by(|a, b| a.0.cmp(&b.0));
    let mut out = Map::new();
    for (k, v) in items {
        out.insert(k, v);
    }
    Value::Object(out)
}

fn finite_number(v: &Value) -> Option<f64> {
    match v {
        Value::Number(n) => n.as_f64().filter(|x| x.is_finite()),
        _ => None,
    }
}

fn int_value(v: &Value) -> Option<i64> {
    match v {
        Value::Number(n) => {
            if let Some(i) = n.as_i64() {
                Some(i)
            } else {
                n.as_u64().and_then(|u| i64::try_from(u).ok())
            }
        }
        _ => None,
    }
}

fn parse_finite_num(v: &Value, what: &str) -> Result<f64, String> {
    match finite_number(v) {
        Some(x) => Ok(x),
        None => Err(format!("{} must be a finite number", what)),
    }
}

fn parse_int_v(v: &Value, what: &str) -> Result<i64, String> {
    match int_value(v) {
        Some(x) => Ok(x),
        None => Err(format!("{} must be an integer", what)),
    }
}

fn expect_keys(m: &Map<String, Value>, keys: &[&str]) -> Result<(), String> {
    for k in m.keys() {
        if !keys.contains(&k.as_str()) {
            return Err(format!("unexpected field: {}", k));
        }
    }
    for k in keys {
        if !m.contains_key(*k) {
            return Err(format!("missing field: {}", k));
        }
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Enumerations and their tables
// ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Level {
    Small,
    Medium,
    Large,
}

impl Level {
    pub fn parse(s: &str) -> Option<Level> {
        match s {
            "small" => Some(Level::Small),
            "medium" => Some(Level::Medium),
            "large" => Some(Level::Large),
            _ => None,
        }
    }
    pub fn name(self) -> &'static str {
        match self {
            Level::Small => "small",
            Level::Medium => "medium",
            Level::Large => "large",
        }
    }
    fn cost_rate(self) -> f64 {
        match self {
            Level::Small => 40.0,
            Level::Medium => 55.0,
            Level::Large => 75.0,
        }
    }
    fn m_per_day(self) -> f64 {
        match self {
            Level::Small => 15.0,
            Level::Medium => 25.0,
            Level::Large => 35.0,
        }
    }
    fn speed_kmh(self) -> i64 {
        match self {
            Level::Small => 30,
            Level::Medium => 50,
            Level::Large => 70,
        }
    }
    fn throughput_factor(self) -> f64 {
        match self {
            Level::Small => 1.0,
            Level::Medium => 1.25,
            Level::Large => 1.5,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Material {
    Asphalt,
    Concrete,
    Cobble,
    Gravel,
}

impl Material {
    pub fn parse(s: &str) -> Option<Material> {
        match s {
            "asphalt" => Some(Material::Asphalt),
            "concrete" => Some(Material::Concrete),
            "cobble" => Some(Material::Cobble),
            "gravel" => Some(Material::Gravel),
            _ => None,
        }
    }
    pub fn name(self) -> &'static str {
        match self {
            Material::Asphalt => "asphalt",
            Material::Concrete => "concrete",
            Material::Cobble => "cobble",
            Material::Gravel => "gravel",
        }
    }
    fn mult(self) -> f64 {
        match self {
            Material::Asphalt => 1.0,
            Material::Concrete => 1.15,
            Material::Cobble => 1.3,
            Material::Gravel => 0.85,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LaneType {
    Pedestrian,
    Bike,
    Car,
    Transit,
    Mixed,
}

impl LaneType {
    pub fn parse(s: &str) -> Option<LaneType> {
        match s {
            "pedestrian" => Some(LaneType::Pedestrian),
            "bike" => Some(LaneType::Bike),
            "car" => Some(LaneType::Car),
            "transit" => Some(LaneType::Transit),
            "mixed" => Some(LaneType::Mixed),
            _ => None,
        }
    }
    pub fn name(self) -> &'static str {
        match self {
            LaneType::Pedestrian => "pedestrian",
            LaneType::Bike => "bike",
            LaneType::Car => "car",
            LaneType::Transit => "transit",
            LaneType::Mixed => "mixed",
        }
    }
    fn width(self) -> f64 {
        match self {
            LaneType::Pedestrian => 2.0,
            LaneType::Bike => 1.8,
            LaneType::Car => 3.25,
            LaneType::Transit => 3.5,
            LaneType::Mixed => 4.0,
        }
    }
    fn cost_rate(self) -> f64 {
        match self {
            LaneType::Pedestrian => 8.0,
            LaneType::Bike => 6.0,
            LaneType::Car => 20.0,
            LaneType::Transit => 30.0,
            LaneType::Mixed => 18.0,
        }
    }
    fn capacity(self) -> f64 {
        match self {
            LaneType::Pedestrian => 3000.0,
            LaneType::Bike => 2500.0,
            LaneType::Car => 1800.0,
            LaneType::Transit => 6000.0,
            LaneType::Mixed => 2200.0,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Dir {
    Fwd,
    Bwd,
}

impl Dir {
    pub fn parse(s: &str) -> Option<Dir> {
        match s {
            "fwd" => Some(Dir::Fwd),
            "bwd" => Some(Dir::Bwd),
            _ => None,
        }
    }
    pub fn name(self) -> &'static str {
        match self {
            Dir::Fwd => "fwd",
            Dir::Bwd => "bwd",
        }
    }
}

// ---------------------------------------------------------------------------
// Geometry
// ---------------------------------------------------------------------------

#[derive(Clone, Debug, PartialEq)]
pub enum Geometry {
    /// Polyline centreline in metres: `(x, z)` vertices, >= 2, non-zero length.
    Polyline(Vec<(f64, f64)>),
    /// Circular arc centreline: counter-clockwise from `start_deg` by `sweep_deg`
    /// (clockwise when negative); `x = cx + r cos(theta)`, `z = cz + r sin(theta)`.
    Arc {
        center: (f64, f64),
        radius: f64,
        start_deg: f64,
        sweep_deg: f64,
    },
}

impl Geometry {
    pub fn length(&self) -> f64 {
        match self {
            Geometry::Polyline(pts) => pts
                .windows(2)
                .map(|w| ((w[1].0 - w[0].0).powi(2) + (w[1].1 - w[0].1).powi(2)).sqrt())
                .sum(),
            Geometry::Arc {
                radius, sweep_deg, ..
            } => radius * sweep_deg.abs() * std::f64::consts::PI / 180.0,
        }
    }

    pub fn is_finite(&self) -> bool {
        match self {
            Geometry::Polyline(pts) => pts.iter().all(|p| p.0.is_finite() && p.1.is_finite()),
            Geometry::Arc {
                center,
                radius,
                start_deg,
                sweep_deg,
            } => {
                center.0.is_finite()
                    && center.1.is_finite()
                    && radius.is_finite()
                    && start_deg.is_finite()
                    && sweep_deg.is_finite()
            }
        }
    }

    pub fn is_valid(&self) -> bool {
        if !self.is_finite() {
            return false;
        }
        match self {
            Geometry::Polyline(pts) => {
                let len = self.length();
                pts.len() >= 2 && len.is_finite() && len > 0.0
            }
            Geometry::Arc {
                radius, sweep_deg, ..
            } => *radius > 0.0 && *sweep_deg != 0.0,
        }
    }

    /// Centreline midpoint: polyline midpoint by arc length; arc point at
    /// `start_deg + sweep_deg / 2` on the circle.
    pub fn midpoint(&self) -> (f64, f64) {
        match self {
            Geometry::Polyline(pts) => {
                let total = self.length();
                let mut remaining = total / 2.0;
                for w in pts.windows(2) {
                    let (ax, az) = w[0];
                    let (bx, bz) = w[1];
                    let seg = ((bx - ax).powi(2) + (bz - az).powi(2)).sqrt();
                    if seg <= 0.0 {
                        continue;
                    }
                    if remaining <= seg {
                        let t = remaining / seg;
                        return (ax + (bx - ax) * t, az + (bz - az) * t);
                    }
                    remaining -= seg;
                }
                *pts.last().unwrap_or(&(0.0, 0.0))
            }
            Geometry::Arc {
                center,
                radius,
                start_deg,
                sweep_deg,
            } => {
                let mid = (start_deg + sweep_deg / 2.0).to_radians();
                (center.0 + radius * mid.cos(), center.1 + radius * mid.sin())
            }
        }
    }

    pub fn to_value(&self) -> Value {
        match self {
            Geometry::Polyline(pts) => obj(vec![
                ("kind", Value::String(String::from("polyline"))),
                (
                    "points",
                    Value::Array(
                        pts.iter()
                            .map(|p| Value::Array(vec![fnum(p.0), fnum(p.1)]))
                            .collect(),
                    ),
                ),
            ]),
            Geometry::Arc {
                center,
                radius,
                start_deg,
                sweep_deg,
            } => obj(vec![
                ("center", Value::Array(vec![fnum(center.0), fnum(center.1)])),
                ("kind", Value::String(String::from("arc"))),
                ("radius", fnum(*radius)),
                ("start_deg", fnum(*start_deg)),
                ("sweep_deg", fnum(*sweep_deg)),
            ]),
        }
    }
}

// ---------------------------------------------------------------------------
// Forecasts
// ---------------------------------------------------------------------------

#[derive(Clone, Debug, PartialEq)]
pub struct Impact {
    pub bike_lanes: i64,
    pub car_lanes: i64,
    pub mixed_lanes: i64,
    pub pedestrian_lanes: i64,
    pub sidewalk_m: f64,
    pub speed_kmh: i64,
    pub throughput: i64,
    pub transit_lanes: i64,
    pub trees: i64,
}

impl Impact {
    pub fn zero() -> Impact {
        Impact {
            bike_lanes: 0,
            car_lanes: 0,
            mixed_lanes: 0,
            pedestrian_lanes: 0,
            sidewalk_m: 0.0,
            speed_kmh: 0,
            throughput: 0,
            transit_lanes: 0,
            trees: 0,
        }
    }

    pub fn to_value(&self) -> Value {
        obj(vec![
            ("bike_lanes", inum(self.bike_lanes)),
            ("car_lanes", inum(self.car_lanes)),
            ("mixed_lanes", inum(self.mixed_lanes)),
            ("pedestrian_lanes", inum(self.pedestrian_lanes)),
            ("sidewalk_m", fnum(self.sidewalk_m)),
            ("speed_kmh", inum(self.speed_kmh)),
            ("throughput", inum(self.throughput)),
            ("transit_lanes", inum(self.transit_lanes)),
            ("trees", inum(self.trees)),
        ])
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct Forecast {
    pub cost: i64,
    pub duration_days: i64,
    pub impact: Impact,
}

impl Forecast {
    pub fn zero() -> Forecast {
        Forecast {
            cost: 0,
            duration_days: 0,
            impact: Impact::zero(),
        }
    }

    pub fn to_value(&self) -> Value {
        obj(vec![
            ("cost", inum(self.cost)),
            ("duration_days", inum(self.duration_days)),
            ("impact", self.impact.to_value()),
        ])
    }
}

// ---------------------------------------------------------------------------
// Lanes, presets, roads, projects
// ---------------------------------------------------------------------------

#[derive(Clone, Debug, PartialEq)]
pub struct Lane {
    pub id: String,
    pub dir: Dir,
    pub lane_type: LaneType,
    pub count: i64,
}

impl Lane {
    pub fn to_value(&self) -> Value {
        obj(vec![
            ("count", inum(self.count)),
            ("dir", Value::String(self.dir.name().to_string())),
            ("id", Value::String(self.id.clone())),
            ("type", Value::String(self.lane_type.name().to_string())),
        ])
    }
}

/// A preset lane config: lanes are listed as `(dir, type, count)` in the
/// canonical order; ids are generated as `<road_id>-l<n>` (1-based position).
pub struct Preset {
    pub level: Level,
    pub material: Material,
    pub lanes: Vec<(Dir, LaneType, i64)>,
    pub sidewalk_m: f64,
    pub reserve_m: f64,
    pub trees_enabled: bool,
    pub trees_spacing_m: f64,
}

impl Preset {
    pub fn lane_list(&self, road_id: &str) -> Vec<Lane> {
        self.lanes
            .iter()
            .enumerate()
            .map(|(i, (dir, lane_type, count))| Lane {
                id: format!("{}-l{}", road_id, i + 1),
                dir: *dir,
                lane_type: *lane_type,
                count: *count,
            })
            .collect()
    }
}

pub const PRESETS: [&str; 3] = ["street_2", "arterial_4", "custom"];

pub fn is_valid_preset(s: &str) -> bool {
    PRESETS.contains(&s)
}

pub fn preset_config(name: &str) -> Preset {
    match name {
        "street_2" => Preset {
            level: Level::Small,
            material: Material::Asphalt,
            lanes: vec![(Dir::Fwd, LaneType::Car, 1), (Dir::Bwd, LaneType::Car, 1)],
            sidewalk_m: 2.5,
            reserve_m: 3.0,
            trees_enabled: true,
            trees_spacing_m: 8.0,
        },
        "arterial_4" => Preset {
            level: Level::Large,
            material: Material::Asphalt,
            lanes: vec![
                (Dir::Fwd, LaneType::Car, 2),
                (Dir::Fwd, LaneType::Bike, 1),
                (Dir::Bwd, LaneType::Car, 2),
                (Dir::Bwd, LaneType::Bike, 1),
            ],
            sidewalk_m: 2.5,
            reserve_m: 3.0,
            trees_enabled: true,
            trees_spacing_m: 8.0,
        },
        // "custom" (and the default) — see COORDINATION #15: the prompt's
        // "15.0 m" is arithmetically inconsistent; the width formula gives 17.5.
        _ => Preset {
            level: Level::Medium,
            material: Material::Asphalt,
            lanes: vec![(Dir::Fwd, LaneType::Car, 1), (Dir::Bwd, LaneType::Car, 1)],
            sidewalk_m: 2.5,
            reserve_m: 3.0,
            trees_enabled: true,
            trees_spacing_m: 8.0,
        },
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct Road {
    pub id: String,
    pub geometry: Geometry,
    pub level: Level,
    pub material: Material,
    pub lanes: Vec<Lane>,
    pub sidewalk_m: f64,
    pub reserve_m: f64,
    pub trees_enabled: bool,
    pub trees_spacing_m: f64,
    pub project_id: Option<String>,
}

impl Road {
    /// `floor(2 * length_m / spacing_m)` when trees are enabled, else 0.
    pub fn trees_count(&self) -> i64 {
        if !self.trees_enabled {
            return 0;
        }
        let raw = 2.0 * self.geometry.length() / self.trees_spacing_m;
        if raw.is_finite() && raw > 0.0 {
            raw.floor() as i64
        } else {
            0
        }
    }

    /// `round3(Σ count*width(type) + 2*sidewalk_m + 2*reserve_m)`.
    pub fn width_m(&self) -> f64 {
        let lane_width: f64 = self
            .lanes
            .iter()
            .map(|l| l.count as f64 * l.lane_type.width())
            .sum();
        round3(lane_width + 2.0 * self.sidewalk_m + 2.0 * self.reserve_m)
    }

    pub fn forecast(&self) -> Forecast {
        let len = self.geometry.length();
        let lvl = self.level;
        let lane_cost: f64 = self
            .lanes
            .iter()
            .map(|l| l.count as f64 * l.lane_type.cost_rate())
            .sum();
        let trees = self.trees_count();
        let raw_cost = len * (lvl.cost_rate() + lane_cost) * self.material.mult()
            + trees as f64 * 120.0
            + 2.0 * self.sidewalk_m * len * 12.0
            + 2.0 * self.reserve_m * len * 6.0;
        let cost = if raw_cost.is_finite() {
            raw_cost.round() as i64
        } else {
            i64::MAX
        };
        let dur = (len / lvl.m_per_day()).ceil().max(1.0);
        let duration_days = if dur.is_finite() { dur as i64 } else { i64::MAX };

        let mut bike = 0i64;
        let mut car = 0i64;
        let mut mixed = 0i64;
        let mut pedestrian = 0i64;
        let mut transit = 0i64;
        let mut capacity = 0.0f64;
        for l in &self.lanes {
            match l.lane_type {
                LaneType::Bike => bike += l.count,
                LaneType::Car => car += l.count,
                LaneType::Mixed => mixed += l.count,
                LaneType::Pedestrian => pedestrian += l.count,
                LaneType::Transit => transit += l.count,
            }
            capacity += l.count as f64 * l.lane_type.capacity();
        }
        let throughput = (capacity * lvl.throughput_factor()).round() as i64;
        let sidewalk_m = if self.sidewalk_m > 0.0 {
            round3(2.0 * len)
        } else {
            0.0
        };

        Forecast {
            cost,
            duration_days,
            impact: Impact {
                bike_lanes: bike,
                car_lanes: car,
                mixed_lanes: mixed,
                pedestrian_lanes: pedestrian,
                sidewalk_m,
                speed_kmh: lvl.speed_kmh(),
                throughput,
                transit_lanes: transit,
                trees,
            },
        }
    }

    pub fn to_value(&self) -> Value {
        obj(vec![
            ("forecast", self.forecast().to_value()),
            ("geometry", self.geometry.to_value()),
            ("id", Value::String(self.id.clone())),
            (
                "lanes",
                Value::Array(self.lanes.iter().map(|l| l.to_value()).collect()),
            ),
            ("level", Value::String(self.level.name().to_string())),
            ("material", Value::String(self.material.name().to_string())),
            (
                "project_id",
                match &self.project_id {
                    Some(p) => Value::String(p.clone()),
                    None => Value::Null,
                },
            ),
            ("reserve_m", fnum(self.reserve_m)),
            ("sidewalk_m", fnum(self.sidewalk_m)),
            (
                "trees",
                obj(vec![
                    ("count", inum(self.trees_count())),
                    ("enabled", Value::Bool(self.trees_enabled)),
                    ("spacing_m", fnum(self.trees_spacing_m)),
                ]),
            ),
            ("width_m", fnum(self.width_m())),
        ])
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct Project {
    pub id: String,
    pub name: String,
    pub road_ids: Vec<String>,
    pub state: String,
}

/// Sum over the project's roads: cost Σ, duration_days Σ (sequential), impact
/// per-key sums with `sidewalk_m` rounded to round3 and `speed_kmh` = max
/// (0 when the project has no roads).
pub fn project_forecast(p: &Project, roads: &[Road]) -> Forecast {
    let mut out = Forecast::zero();
    let mut sidewalk_sum = 0.0f64;
    for rid in &p.road_ids {
        if let Some(r) = roads.iter().find(|r| &r.id == rid) {
            let f = r.forecast();
            out.cost = out.cost.saturating_add(f.cost);
            out.duration_days = out.duration_days.saturating_add(f.duration_days);
            out.impact.bike_lanes += f.impact.bike_lanes;
            out.impact.car_lanes += f.impact.car_lanes;
            out.impact.mixed_lanes += f.impact.mixed_lanes;
            out.impact.pedestrian_lanes += f.impact.pedestrian_lanes;
            sidewalk_sum += f.impact.sidewalk_m;
            out.impact.speed_kmh = out.impact.speed_kmh.max(f.impact.speed_kmh);
            out.impact.throughput += f.impact.throughput;
            out.impact.transit_lanes += f.impact.transit_lanes;
            out.impact.trees += f.impact.trees;
        }
    }
    out.impact.sidewalk_m = round3(sidewalk_sum);
    out
}

impl Project {
    pub fn to_value(&self, roads: &[Road]) -> Value {
        obj(vec![
            ("forecast", project_forecast(self, roads).to_value()),
            ("id", Value::String(self.id.clone())),
            ("name", Value::String(self.name.clone())),
            (
                "road_ids",
                Value::Array(
                    self.road_ids
                        .iter()
                        .map(|s| Value::String(s.clone()))
                        .collect(),
                ),
            ),
            ("state", Value::String(self.state.clone())),
        ])
    }
}

// ---------------------------------------------------------------------------
// Command argument parsing (errors are `(code, message)`)
// ---------------------------------------------------------------------------

fn e<T>(code: &str, message: impl Into<String>) -> Result<T, (String, String)> {
    Err((code.to_string(), message.into()))
}

/// Parse a `lanes` array for a road with id `road_id`. Missing lane ids become
/// `<road_id>-l<n>` (1-based position). Full lane list validation.
pub fn parse_lanes_value(v: &Value, road_id: &str) -> Result<Vec<Lane>, (String, String)> {
    let arr = match v {
        Value::Array(a) => a,
        _ => return e("bad_args", "lanes must be an array"),
    };
    let mut lanes: Vec<Lane> = Vec::with_capacity(arr.len());
    for (i, item) in arr.iter().enumerate() {
        let m = match item {
            Value::Object(m) => m,
            _ => return e("bad_args", format!("lanes[{}] must be an object", i)),
        };
        let id = match m.get("id") {
            None => format!("{}-l{}", road_id, i + 1),
            Some(Value::String(s)) if !s.is_empty() => s.clone(),
            _ => {
                return e(
                    "bad_args",
                    format!("lanes[{}].id must be a non-empty string", i),
                )
            }
        };
        let dir = match m.get("dir") {
            Some(Value::String(s)) => match Dir::parse(s) {
                Some(d) => d,
                None => return e("invalid_dir", format!("lanes[{}].dir must be fwd or bwd", i)),
            },
            Some(_) => return e("bad_args", format!("lanes[{}].dir must be a string", i)),
            None => return e("bad_args", format!("lanes[{}].dir is required", i)),
        };
        let lane_type = match m.get("type") {
            Some(Value::String(s)) => match LaneType::parse(s) {
                Some(t) => t,
                None => {
                    return e(
                        "unknown_lane_type",
                        format!("lanes[{}].type is unknown", i),
                    )
                }
            },
            Some(_) => return e("bad_args", format!("lanes[{}].type must be a string", i)),
            None => return e("bad_args", format!("lanes[{}].type is required", i)),
        };
        let count = match m.get("count").and_then(int_value) {
            Some(n) if (1..=6).contains(&n) => n,
            _ => {
                return e(
                    "invalid_lane_count",
                    format!("lanes[{}].count must be an integer in 1..=6", i),
                )
            }
        };
        lanes.push(Lane {
            id,
            dir,
            lane_type,
            count,
        });
    }
    let mut seen: HashSet<&str> = HashSet::new();
    for l in &lanes {
        if !seen.insert(l.id.as_str()) {
            return e("duplicate_lane_id", format!("duplicate lane id: {}", l.id));
        }
    }
    if lanes.iter().map(|l| l.count).sum::<i64>() == 0 {
        return e("no_lanes", "road needs at least one lane");
    }
    Ok(lanes)
}

pub fn parse_level_field(obj: &Map<String, Value>) -> Result<Option<Level>, (String, String)> {
    match obj.get("level") {
        None => Ok(None),
        Some(Value::String(s)) => match Level::parse(s) {
            Some(l) => Ok(Some(l)),
            None => e("invalid_level", "level must be small, medium or large"),
        },
        Some(_) => e("bad_args", "level must be a string"),
    }
}

pub fn parse_material_field(obj: &Map<String, Value>) -> Result<Option<Material>, (String, String)> {
    match obj.get("material") {
        None => Ok(None),
        Some(Value::String(s)) => match Material::parse(s) {
            Some(m) => Ok(Some(m)),
            None => e("invalid_material", "material is unknown"),
        },
        Some(_) => e("bad_args", "material must be a string"),
    }
}

pub fn parse_sidewalk_field(obj: &Map<String, Value>) -> Result<Option<f64>, (String, String)> {
    match obj.get("sidewalk_m") {
        None => Ok(None),
        Some(v) => match finite_number(v) {
            Some(x) if (0.0..=10.0).contains(&x) => Ok(Some(x)),
            Some(_) => e("invalid_sidewalk", "sidewalk_m must be in 0..=10"),
            None => e("bad_args", "sidewalk_m must be a number"),
        },
    }
}

pub fn parse_reserve_field(obj: &Map<String, Value>) -> Result<Option<f64>, (String, String)> {
    match obj.get("reserve_m") {
        None => Ok(None),
        Some(v) => match finite_number(v) {
            Some(x) if (0.0..=20.0).contains(&x) => Ok(Some(x)),
            Some(_) => e("invalid_reserve", "reserve_m must be in 0..=20"),
            None => e("bad_args", "reserve_m must be a number"),
        },
    }
}

/// Parse the optional `trees: {enabled?, spacing_m?}` object.
pub fn parse_trees_field(
    obj: &Map<String, Value>,
) -> Result<(Option<bool>, Option<f64>), (String, String)> {
    match obj.get("trees") {
        None => Ok((None, None)),
        Some(Value::Object(t)) => {
            let enabled = match t.get("enabled") {
                None => None,
                Some(Value::Bool(b)) => Some(*b),
                Some(_) => return e("bad_args", "trees.enabled must be a boolean"),
            };
            let spacing = match t.get("spacing_m") {
                None => None,
                Some(v) => match finite_number(v) {
                    Some(x) if x > 0.0 => Some(x),
                    _ => return e("bad_args", "trees.spacing_m must be a number > 0"),
                },
            };
            Ok((enabled, spacing))
        }
        Some(_) => e("bad_args", "trees must be an object"),
    }
}

pub fn parse_point_value(v: &Value) -> Result<(f64, f64), (String, String)> {
    match v {
        Value::Array(a) if a.len() == 2 => match (finite_number(&a[0]), finite_number(&a[1])) {
            (Some(x), Some(z)) => Ok((x, z)),
            _ => e("bad_args", "point must be [x,z] numbers"),
        },
        _ => e("bad_args", "point must be [x,z]"),
    }
}

pub fn parse_points_value(v: &Value) -> Result<Vec<(f64, f64)>, (String, String)> {
    match v {
        Value::Array(a) => {
            let mut out = Vec::with_capacity(a.len());
            for (i, p) in a.iter().enumerate() {
                match parse_point_value(p) {
                    Ok(pt) => out.push(pt),
                    Err(_) => {
                        return e("bad_args", format!("points[{}] must be [x,z] numbers", i))
                    }
                }
            }
            Ok(out)
        }
        _ => e("bad_args", "points must be an array"),
    }
}

/// Validate a polyline and build its geometry (`bad_geometry` on <2 points or
/// zero total length).
pub fn polyline_geometry(points: Vec<(f64, f64)>) -> Result<Geometry, (String, String)> {
    if points.len() < 2 {
        return e("bad_geometry", "polyline needs at least 2 points");
    }
    let g = Geometry::Polyline(points);
    if !g.is_valid() {
        return e("bad_geometry", "polyline must have non-zero finite length");
    }
    Ok(g)
}

/// Parse and validate an `arc` object (`bad_args` shape, `bad_geometry` radius
/// <= 0 or sweep == 0).
pub fn parse_arc_value(v: &Value) -> Result<Geometry, (String, String)> {
    let m = match v {
        Value::Object(m) => m,
        _ => return e("bad_args", "arc must be an object"),
    };
    let center = match m.get("center") {
        Some(c) => match parse_point_value(c) {
            Ok(pt) => pt,
            Err(_) => return e("bad_args", "arc.center must be [x,z] numbers"),
        },
        None => return e("bad_args", "arc.center is required"),
    };
    let radius = match m.get("radius").and_then(finite_number) {
        Some(x) => x,
        None => return e("bad_args", "arc.radius must be a number"),
    };
    let start_deg = match m.get("start_deg").and_then(finite_number) {
        Some(x) => x,
        None => return e("bad_args", "arc.start_deg must be a number"),
    };
    let sweep_deg = match m.get("sweep_deg").and_then(finite_number) {
        Some(x) => x,
        None => return e("bad_args", "arc.sweep_deg must be a number"),
    };
    if radius <= 0.0 {
        return e("bad_geometry", "arc.radius must be > 0");
    }
    if sweep_deg == 0.0 {
        return e("bad_geometry", "arc.sweep_deg must not be 0");
    }
    Ok(Geometry::Arc {
        center,
        radius,
        start_deg,
        sweep_deg,
    })
}

// ---------------------------------------------------------------------------
// Save-state parsing (errors are strings; lib.rs maps them to `bad_format`)
// ---------------------------------------------------------------------------

pub fn parse_road_draft_value(v: &Value) -> Result<Vec<(f64, f64)>, String> {
    match v {
        Value::Null => Ok(Vec::new()),
        Value::Object(m) => {
            expect_keys(m, &["points"])?;
            let arr = m
                .get("points")
                .and_then(|x| x.as_array())
                .ok_or("road_draft.points must be an array")?;
            let mut out = Vec::with_capacity(arr.len());
            for p in arr {
                let a = p
                    .as_array()
                    .filter(|a| a.len() == 2)
                    .ok_or("road_draft point must be [x,z]")?;
                out.push((
                    parse_finite_num(&a[0], "road_draft point")?,
                    parse_finite_num(&a[1], "road_draft point")?,
                ));
            }
            Ok(out)
        }
        _ => Err(String::from("road_draft must be null or an object")),
    }
}

pub fn parse_selection_value(v: &Value) -> Result<Option<String>, String> {
    match v {
        Value::Null => Ok(None),
        Value::Object(m) => {
            expect_keys(m, &["id", "kind"])?;
            let id = m
                .get("id")
                .and_then(|x| x.as_str())
                .filter(|s| !s.is_empty())
                .ok_or("selection.id must be a non-empty string")?
                .to_string();
            match m.get("kind") {
                Some(Value::String(k)) if k == "road" => Ok(Some(id)),
                _ => Err(String::from("selection.kind must be \"road\"")),
            }
        }
        _ => Err(String::from("selection must be null or an object")),
    }
}

fn validate_forecast_shape(v: &Value) -> Result<(), String> {
    let m = v.as_object().ok_or("forecast must be an object")?;
    expect_keys(m, &["cost", "duration_days", "impact"])?;
    parse_int_v(m.get("cost").unwrap(), "forecast.cost")?;
    parse_int_v(m.get("duration_days").unwrap(), "forecast.duration_days")?;
    let im = m
        .get("impact")
        .and_then(|x| x.as_object())
        .ok_or("forecast.impact must be an object")?;
    expect_keys(
        im,
        &[
            "bike_lanes",
            "car_lanes",
            "mixed_lanes",
            "pedestrian_lanes",
            "sidewalk_m",
            "speed_kmh",
            "throughput",
            "transit_lanes",
            "trees",
        ],
    )?;
    for k in [
        "bike_lanes",
        "car_lanes",
        "mixed_lanes",
        "pedestrian_lanes",
        "speed_kmh",
        "throughput",
        "transit_lanes",
        "trees",
    ] {
        parse_int_v(im.get(k).unwrap(), "forecast.impact field")?;
    }
    parse_finite_num(im.get("sidewalk_m").unwrap(), "forecast.impact.sidewalk_m")?;
    Ok(())
}

fn parse_geometry_value(v: &Value) -> Result<Geometry, String> {
    let m = v.as_object().ok_or("geometry must be an object")?;
    match m.get("kind").and_then(|k| k.as_str()) {
        Some("polyline") => {
            expect_keys(m, &["kind", "points"])?;
            let arr = m
                .get("points")
                .and_then(|p| p.as_array())
                .ok_or("geometry.points must be an array")?;
            let mut pts = Vec::with_capacity(arr.len());
            for p in arr {
                let a = p
                    .as_array()
                    .filter(|a| a.len() == 2)
                    .ok_or("geometry point must be [x,z]")?;
                pts.push((
                    parse_finite_num(&a[0], "geometry point")?,
                    parse_finite_num(&a[1], "geometry point")?,
                ));
            }
            let g = Geometry::Polyline(pts);
            if !g.is_valid() {
                return Err(String::from("invalid polyline geometry"));
            }
            Ok(g)
        }
        Some("arc") => {
            expect_keys(
                m,
                &["center", "kind", "radius", "start_deg", "sweep_deg"],
            )?;
            let c = m
                .get("center")
                .and_then(|c| c.as_array())
                .filter(|a| a.len() == 2)
                .ok_or("geometry.center must be [x,z]")?;
            let center = (
                parse_finite_num(&c[0], "geometry.center")?,
                parse_finite_num(&c[1], "geometry.center")?,
            );
            let radius = parse_finite_num(m.get("radius").unwrap(), "geometry.radius")?;
            let start_deg = parse_finite_num(m.get("start_deg").unwrap(), "geometry.start_deg")?;
            let sweep_deg = parse_finite_num(m.get("sweep_deg").unwrap(), "geometry.sweep_deg")?;
            let g = Geometry::Arc {
                center,
                radius,
                start_deg,
                sweep_deg,
            };
            if !g.is_valid() {
                return Err(String::from("invalid arc geometry"));
            }
            Ok(g)
        }
        None => Err(String::from("geometry.kind is required")),
        _ => Err(String::from("geometry.kind must be polyline or arc")),
    }
}

fn parse_lane_value(v: &Value) -> Result<Lane, String> {
    let m = v.as_object().ok_or("lane must be an object")?;
    expect_keys(m, &["count", "dir", "id", "type"])?;
    let count = parse_int_v(m.get("count").unwrap(), "lane.count")?;
    if !(1..=6).contains(&count) {
        return Err(String::from("lane.count out of range"));
    }
    let dir = m
        .get("dir")
        .and_then(|x| x.as_str())
        .and_then(Dir::parse)
        .ok_or("lane.dir invalid")?;
    let lane_type = m
        .get("type")
        .and_then(|x| x.as_str())
        .and_then(LaneType::parse)
        .ok_or("lane.type invalid")?;
    let id = m
        .get("id")
        .and_then(|x| x.as_str())
        .filter(|s| !s.is_empty())
        .ok_or("lane.id invalid")?
        .to_string();
    Ok(Lane {
        id,
        dir,
        lane_type,
        count,
    })
}

pub fn parse_road_value(v: &Value) -> Result<Road, String> {
    let m = v.as_object().ok_or("road must be an object")?;
    expect_keys(
        m,
        &[
            "forecast",
            "geometry",
            "id",
            "lanes",
            "level",
            "material",
            "project_id",
            "reserve_m",
            "sidewalk_m",
            "trees",
            "width_m",
        ],
    )?;
    validate_forecast_shape(m.get("forecast").unwrap())?;
    let geometry = parse_geometry_value(m.get("geometry").unwrap())?;
    let id = m
        .get("id")
        .and_then(|x| x.as_str())
        .filter(|s| !s.is_empty())
        .ok_or("road.id must be a non-empty string")?
        .to_string();
    let lanes_arr = m
        .get("lanes")
        .and_then(|x| x.as_array())
        .ok_or("road.lanes must be an array")?;
    if lanes_arr.is_empty() {
        return Err(String::from("road.lanes must not be empty"));
    }
    let mut lanes = Vec::with_capacity(lanes_arr.len());
    for l in lanes_arr {
        lanes.push(parse_lane_value(l)?);
    }
    let mut seen: HashSet<&str> = HashSet::new();
    for l in &lanes {
        if !seen.insert(l.id.as_str()) {
            return Err(String::from("duplicate lane id"));
        }
    }
    let level = m
        .get("level")
        .and_then(|x| x.as_str())
        .and_then(Level::parse)
        .ok_or("road.level invalid")?;
    let material = m
        .get("material")
        .and_then(|x| x.as_str())
        .and_then(Material::parse)
        .ok_or("road.material invalid")?;
    let project_id = match m.get("project_id").unwrap() {
        Value::Null => None,
        Value::String(s) if !s.is_empty() => Some(s.clone()),
        _ => return Err(String::from("road.project_id must be null or a non-empty string")),
    };
    let reserve_m = parse_finite_num(m.get("reserve_m").unwrap(), "road.reserve_m")?;
    if !(0.0..=20.0).contains(&reserve_m) {
        return Err(String::from("road.reserve_m out of range"));
    }
    let sidewalk_m = parse_finite_num(m.get("sidewalk_m").unwrap(), "road.sidewalk_m")?;
    if !(0.0..=10.0).contains(&sidewalk_m) {
        return Err(String::from("road.sidewalk_m out of range"));
    }
    let tm = m
        .get("trees")
        .and_then(|x| x.as_object())
        .ok_or("road.trees must be an object")?;
    expect_keys(tm, &["count", "enabled", "spacing_m"])?;
    parse_int_v(tm.get("count").unwrap(), "trees.count")?;
    let enabled = match tm.get("enabled").unwrap() {
        Value::Bool(b) => *b,
        _ => return Err(String::from("trees.enabled must be a boolean")),
    };
    let spacing_m = parse_finite_num(tm.get("spacing_m").unwrap(), "trees.spacing_m")?;
    if spacing_m <= 0.0 {
        return Err(String::from("trees.spacing_m must be > 0"));
    }
    parse_finite_num(m.get("width_m").unwrap(), "road.width_m")?;
    Ok(Road {
        id,
        geometry,
        level,
        material,
        lanes,
        sidewalk_m,
        reserve_m,
        trees_enabled: enabled,
        trees_spacing_m: spacing_m,
        project_id,
    })
}

pub fn parse_project_value(v: &Value) -> Result<Project, String> {
    let m = v.as_object().ok_or("project must be an object")?;
    expect_keys(m, &["forecast", "id", "name", "road_ids", "state"])?;
    validate_forecast_shape(m.get("forecast").unwrap())?;
    let id = m
        .get("id")
        .and_then(|x| x.as_str())
        .filter(|s| !s.is_empty())
        .ok_or("project.id must be a non-empty string")?
        .to_string();
    let name = m
        .get("name")
        .and_then(|x| x.as_str())
        .ok_or("project.name must be a string")?
        .to_string();
    let rids = m
        .get("road_ids")
        .and_then(|x| x.as_array())
        .ok_or("project.road_ids must be an array")?;
    let mut road_ids = Vec::with_capacity(rids.len());
    for r in rids {
        let s = r
            .as_str()
            .ok_or("project.road_ids entries must be strings")?;
        road_ids.push(s.to_string());
    }
    let state = m
        .get("state")
        .and_then(|x| x.as_str())
        .ok_or("project.state must be a string")?;
    if state != "draft" {
        return Err(String::from("project.state must be \"draft\""));
    }
    Ok(Project {
        id,
        name,
        road_ids,
        state: state.to_string(),
    })
}
