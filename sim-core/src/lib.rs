//! Pure-Rust state model and command dispatcher for open-sim P0.1.
//!
//! No Godot dependency lives here: `State` owns plain data, can be sent across
//! threads, and every public entry point is total over arbitrary input.

use serde_json::{Map, Number, Value};

const VERSION: i64 = 1;
const DEFAULT_SAVE_PATH: &str = "out/city.osim";

const TOOLS: [&str; 6] = ["select", "road", "zone", "recreation", "parcel", "delete"];
const SPEEDS: [i64; 3] = [1, 4, 8];

const STATE_KEYS: [&str; 14] = [
    "budget",
    "camera",
    "date",
    "day",
    "parcels",
    "playing",
    "projects",
    "recreations",
    "roads",
    "selection",
    "seed",
    "speed",
    "tool",
    "version",
];

const CAMERA_KEYS: [&str; 5] = ["distance", "pitch", "target_x", "target_z", "yaw"];

// ---------------------------------------------------------------------------
// Canonical JSON helpers
// ---------------------------------------------------------------------------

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

fn canonicalize(value: Value) -> Value {
    match value {
        Value::Object(map) => {
            let mut items: Vec<(String, Value)> = map.into_iter().collect();
            items.sort_by(|a, b| a.0.cmp(&b.0));
            let mut out = Map::new();
            for (k, v) in items {
                out.insert(k, canonicalize(v));
            }
            Value::Object(out)
        }
        Value::Array(arr) => Value::Array(arr.into_iter().map(canonicalize).collect()),
        other => other,
    }
}

/// Build an object whose keys are sorted recursively regardless of whether
/// serde_json's `preserve_order` feature happens to be enabled by another
/// crate in the workspace.
fn sorted_object(entries: Vec<(String, Value)>) -> Value {
    let mut items: Vec<(String, Value)> = entries
        .into_iter()
        .map(|(k, v)| (k, canonicalize(v)))
        .collect();
    items.sort_by(|a, b| a.0.cmp(&b.0));
    let mut out = Map::new();
    for (k, v) in items {
        out.insert(k, v);
    }
    Value::Object(out)
}

macro_rules! obey {
    ($(($k:expr, $v:expr)),* $(,)?) => {
        sorted_object(vec![ $( (String::from($k), $v) ),* ])
    };
}

fn to_canonical_string(value: &Value) -> String {
    serde_json::to_string(value).unwrap_or_else(|_| String::from("null"))
}

// ---------------------------------------------------------------------------
// Calendar math (epoch day 0 = 2026-01-01, proleptic Gregorian)
// ---------------------------------------------------------------------------

fn days_from_civil(y: i64, m: i64, d: i64) -> i64 {
    let y = if m <= 2 { y - 1 } else { y };
    let era = (if y >= 0 { y } else { y - 399 }) / 400;
    let yoe = y - era * 400;
    let mp = if m > 2 { m - 3 } else { m + 9 };
    let doy = (153 * mp + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146097 + doe - 719468
}

fn civil_from_days(days_since_unix: i128) -> (i128, i128, i128) {
    let z = days_since_unix + 719468;
    let era = if z >= 0 { z } else { z - 146096 } / 146097;
    let doe = z - era * 146097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = if m <= 2 { y + 1 } else { y };
    (y, m, d)
}

pub(crate) fn day_to_date(day: i64) -> String {
    let epoch = days_from_civil(2026, 1, 1) as i128;
    let z = epoch + day as i128;
    let (y, m, d) = civil_from_days(z);
    format!("{:04}-{:02}-{:02}", y, m, d)
}

// ---------------------------------------------------------------------------
// Core state
// ---------------------------------------------------------------------------

#[derive(Clone, Debug, PartialEq)]
struct Camera {
    distance: f64,
    pitch: f64,
    target_x: f64,
    target_z: f64,
    yaw: f64,
}

impl Default for Camera {
    fn default() -> Self {
        Self {
            distance: 240.0,
            pitch: 55.0,
            target_x: 0.0,
            target_z: 0.0,
            yaw: 35.0,
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
struct CoreState {
    version: i64,
    seed: i64,
    day: i64,
    speed: i64,
    playing: bool,
    tool: String,
    camera: Camera,
    selection: Value,
    parcels: Vec<Value>,
    projects: Vec<Value>,
    recreations: Vec<Value>,
    roads: Vec<Value>,
    budget: String,
}

impl CoreState {
    fn initial(seed: i64) -> Self {
        Self {
            version: VERSION,
            seed,
            day: 0,
            speed: 1,
            playing: false,
            tool: String::from("select"),
            camera: Camera::default(),
            selection: Value::Null,
            parcels: Vec::new(),
            projects: Vec::new(),
            recreations: Vec::new(),
            roads: Vec::new(),
            budget: String::from("unlimited"),
        }
    }

    fn camera_value(&self) -> Value {
        obey!(
            ("distance", fnum(self.camera.distance)),
            ("pitch", fnum(self.camera.pitch)),
            ("target_x", fnum(self.camera.target_x)),
            ("target_z", fnum(self.camera.target_z)),
            ("yaw", fnum(self.camera.yaw)),
        )
    }

    fn state_entries(&self) -> Vec<(String, Value)> {
        vec![
            (String::from("budget"), Value::String(self.budget.clone())),
            (String::from("camera"), self.camera_value()),
            (String::from("date"), Value::String(day_to_date(self.day))),
            (String::from("day"), inum(self.day)),
            (String::from("parcels"), Value::Array(self.parcels.clone())),
            (String::from("playing"), Value::Bool(self.playing)),
            (String::from("projects"), Value::Array(self.projects.clone())),
            (
                String::from("recreations"),
                Value::Array(self.recreations.clone()),
            ),
            (String::from("roads"), Value::Array(self.roads.clone())),
            (String::from("selection"), self.selection.clone()),
            (String::from("seed"), inum(self.seed)),
            (String::from("speed"), inum(self.speed)),
            (String::from("tool"), Value::String(self.tool.clone())),
            (String::from("version"), inum(self.version)),
        ]
    }

    fn state_without_stats(&self) -> Value {
        sorted_object(self.state_entries())
    }
}

#[derive(Clone, Debug)]
pub struct State {
    core: CoreState,
    last_cmd: String,
    undo_stack: Vec<CoreState>,
    redo_stack: Vec<CoreState>,
}

impl Default for State {
    fn default() -> Self {
        Self::new(1)
    }
}

// ---------------------------------------------------------------------------
// Argument and reply helpers
// ---------------------------------------------------------------------------

fn success_reply(cmd: &str, result: Value) -> String {
    let reply = obey!(
        ("cmd", Value::String(cmd.to_string())),
        ("ok", Value::Bool(true)),
        ("result", result),
    );
    to_canonical_string(&reply)
}

fn error_reply(cmd: &str, code: &str, message: &str) -> String {
    let reply = obey!(
        ("cmd", Value::String(cmd.to_string())),
        ("error", Value::String(code.to_string())),
        ("message", Value::String(message.to_string())),
        ("ok", Value::Bool(false)),
    );
    to_canonical_string(&reply)
}

fn err<T>(code: &str, message: impl Into<String>) -> Result<T, (String, String)> {
    Err((code.to_string(), message.into()))
}

fn get_number(obj: &Map<String, Value>, key: &str) -> Option<f64> {
    match obj.get(key) {
        Some(Value::Number(n)) => n.as_f64().filter(|v| v.is_finite()),
        _ => None,
    }
}

fn get_int(obj: &Map<String, Value>, key: &str) -> Option<i64> {
    match obj.get(key) {
        Some(Value::Number(n)) => {
            if let Some(i) = n.as_i64() {
                Some(i)
            } else if let Some(u) = n.as_u64() {
                i64::try_from(u).ok()
            } else {
                None
            }
        }
        _ => None,
    }
}

fn is_json_integer(n: &Number) -> bool {
    n.is_i64() || n.is_u64()
}

fn get_string<'a>(obj: &'a Map<String, Value>, key: &str) -> Option<&'a str> {
    match obj.get(key) {
        Some(Value::String(s)) => Some(s.as_str()),
        _ => None,
    }
}

fn parse_stats(stats_json: &str) -> Value {
    fn defaults() -> Value {
        obey!(
            ("draw_calls", inum(0)),
            ("frame_p95_ms", Value::Null),
            ("instances", inum(0)),
            ("primitives", inum(0)),
        )
    }

    let root: Value = match serde_json::from_str(stats_json) {
        Ok(v) => v,
        Err(_) => return defaults(),
    };
    let obj = match root {
        Value::Object(o) => o,
        _ => return defaults(),
    };

    let read_count = |key: &str| -> i64 {
        match obj.get(key) {
            Some(Value::Number(n)) => {
                if let Some(i) = n.as_i64() {
                    i
                } else if let Some(u) = n.as_u64() {
                    i64::try_from(u).unwrap_or(i64::MAX)
                } else {
                    0
                }
            }
            _ => 0,
        }
    };

    let p95 = match obj.get("frame_p95_ms") {
        Some(Value::Number(n)) => match n.as_f64() {
            Some(v) if v.is_finite() => fnum(v),
            _ => Value::Null,
        },
        _ => Value::Null,
    };

    obey!(
        ("draw_calls", inum(read_count("draw_calls"))),
        ("frame_p95_ms", p95),
        ("instances", inum(read_count("instances"))),
        ("primitives", inum(read_count("primitives"))),
    )
}

fn parse_camera(obj: &Map<String, Value>) -> Result<Camera, (String, String)> {
    for k in obj.keys() {
        if !CAMERA_KEYS.contains(&k.as_str()) {
            return err("bad_format", format!("unexpected camera field: {}", k));
        }
    }
    let distance = match get_number(obj, "distance") {
        Some(v) => v,
        None => return err("bad_format", "camera.distance must be a number"),
    };
    let pitch = match get_number(obj, "pitch") {
        Some(v) => v,
        None => return err("bad_format", "camera.pitch must be a number"),
    };
    let target_x = match get_number(obj, "target_x") {
        Some(v) => v,
        None => return err("bad_format", "camera.target_x must be a number"),
    };
    let target_z = match get_number(obj, "target_z") {
        Some(v) => v,
        None => return err("bad_format", "camera.target_z must be a number"),
    };
    let yaw = match get_number(obj, "yaw") {
        Some(v) => v,
        None => return err("bad_format", "camera.yaw must be a number"),
    };
    Ok(Camera {
        distance,
        pitch,
        target_x,
        target_z,
        yaw,
    })
}

fn parse_state_object(obj: &Map<String, Value>) -> Result<CoreState, (String, String)> {
    for k in obj.keys() {
        if !STATE_KEYS.contains(&k.as_str()) {
            return err("bad_format", format!("unexpected state field: {}", k));
        }
    }
    for k in STATE_KEYS {
        if !obj.contains_key(k) {
            return err("bad_format", format!("missing state field: {}", k));
        }
    }

    match obj.get("version") {
        Some(Value::Number(n)) if n.as_i64() == Some(VERSION) => {}
        _ => return err("bad_format", "state.version must be 1"),
    }

    let seed = match get_int(obj, "seed") {
        Some(v) => v,
        None => return err("bad_format", "state.seed must be an integer"),
    };
    let day = match get_int(obj, "day") {
        Some(v) if v >= 0 => v,
        _ => return err("bad_format", "state.day must be a non-negative integer"),
    };
    let speed = match get_int(obj, "speed") {
        Some(v) if SPEEDS.contains(&v) => v,
        _ => return err("bad_format", "state.speed must be 1, 4 or 8"),
    };
    let playing = match obj.get("playing") {
        Some(Value::Bool(b)) => *b,
        _ => return err("bad_format", "state.playing must be a boolean"),
    };
    let tool = match get_string(obj, "tool") {
        Some(s) if TOOLS.contains(&s) => s.to_string(),
        _ => return err("bad_format", "state.tool is invalid"),
    };
    let budget = match get_string(obj, "budget") {
        Some("unlimited") => String::from("unlimited"),
        _ => return err("bad_format", "state.budget must be \"unlimited\""),
    };
    match obj.get("date") {
        Some(Value::String(_)) => {}
        _ => return err("bad_format", "state.date must be a string"),
    }
    match obj.get("selection") {
        Some(Value::Null) => {}
        _ => return err("bad_format", "state.selection must be null"),
    }
    let camera = match obj.get("camera") {
        Some(Value::Object(cam)) => parse_camera(cam)?,
        _ => return err("bad_format", "state.camera must be an object"),
    };

    let parse_array = |key: &str| -> Result<Vec<Value>, (String, String)> {
        match obj.get(key) {
            Some(Value::Array(arr)) => Ok(arr.iter().cloned().map(canonicalize).collect()),
            _ => err("bad_format", format!("state.{} must be an array", key)),
        }
    };

    let parcels = parse_array("parcels")?;
    let projects = parse_array("projects")?;
    let recreations = parse_array("recreations")?;
    let roads = parse_array("roads")?;

    Ok(CoreState {
        version: VERSION,
        seed,
        day,
        speed,
        playing,
        tool,
        camera,
        selection: Value::Null,
        parcels,
        projects,
        recreations,
        roads,
        budget,
    })
}

fn parse_save_text(text: &str) -> Result<CoreState, (String, String)> {
    let root_val: Value = match serde_json::from_str(text) {
        Ok(v) => v,
        Err(e) => return err("bad_format", format!("malformed JSON: {}", e)),
    };
    let root = match root_val {
        Value::Object(o) => o,
        _ => return err("bad_format", "save root must be a JSON object"),
    };

    match root.get("format") {
        Some(Value::String(s)) if s == "osim" => {}
        _ => return err("bad_format", "missing or invalid format"),
    }

    let version_val = match root.get("version") {
        Some(v) => v,
        None => return err("bad_format", "missing version"),
    };
    match version_val {
        Value::Number(n) => {
            if !is_json_integer(n) {
                return err("bad_format", "version must be an integer");
            }
            if n.as_i64() != Some(VERSION) {
                return err("bad_version", format!("unsupported version {}", n));
            }
        }
        _ => return err("bad_format", "version must be an integer"),
    }

    for k in root.keys() {
        if !matches!(k.as_str(), "format" | "state" | "version") {
            return err("bad_format", format!("unexpected save field: {}", k));
        }
    }

    let state_obj = match root.get("state") {
        Some(Value::Object(o)) => o,
        _ => return err("bad_format", "missing or invalid state"),
    };
    parse_state_object(state_obj)
}

// ---------------------------------------------------------------------------
// Public State API
// ---------------------------------------------------------------------------

impl State {
    pub fn new(seed: i64) -> Self {
        Self {
            core: CoreState::initial(seed),
            last_cmd: String::from("select"),
            undo_stack: Vec::new(),
            redo_stack: Vec::new(),
        }
    }

    pub fn new_world(&mut self, seed: i64) {
        self.core = CoreState::initial(seed);
        self.last_cmd = String::from("select");
        self.undo_stack.clear();
        self.redo_stack.clear();
    }

    fn commit(&mut self, next: CoreState) {
        self.undo_stack.push(self.core.clone());
        self.redo_stack.clear();
        self.core = next;
    }

    fn view_value(&self) -> Value {
        let counts = obey!(
            ("parcels", inum(self.core.parcels.len() as i64)),
            ("projects", inum(self.core.projects.len() as i64)),
            ("recreations", inum(self.core.recreations.len() as i64)),
            ("roads", inum(self.core.roads.len() as i64)),
        );
        obey!(
            ("budget", Value::String(self.core.budget.clone())),
            ("camera", self.core.camera_value()),
            ("counts", counts),
            ("date", Value::String(day_to_date(self.core.day))),
            ("day", inum(self.core.day)),
            ("last_cmd", Value::String(self.last_cmd.clone())),
            ("playing", Value::Bool(self.core.playing)),
            ("selection", self.core.selection.clone()),
            ("speed", inum(self.core.speed)),
            ("tool", Value::String(self.core.tool.clone())),
        )
    }

    pub fn view_json(&self) -> String {
        to_canonical_string(&self.view_value())
    }

    fn dump_value(&self, stats_json: &str) -> Value {
        let mut entries = self.core.state_entries();
        entries.push((String::from("render_stats"), parse_stats(stats_json)));
        sorted_object(entries)
    }

    pub fn dump_json(&self, stats_json: &str) -> String {
        to_canonical_string(&self.dump_value(stats_json))
    }

    fn save_text(&self) -> String {
        let root = obey!(
            ("format", Value::String(String::from("osim"))),
            ("state", self.core.state_without_stats()),
            ("version", inum(VERSION)),
        );
        to_canonical_string(&root)
    }

    fn save_core(&self, path: &str) -> Result<u64, (String, String)> {
        let text = self.save_text();
        match std::fs::write(path, text.as_bytes()) {
            Ok(()) => Ok(text.len() as u64),
            Err(e) => err("io_error", e.to_string()),
        }
    }

    fn load_core(&self, path: &str) -> Result<CoreState, (String, String)> {
        let text = match std::fs::read_to_string(path) {
            Ok(t) => t,
            Err(e) => return err("io_error", e.to_string()),
        };
        parse_save_text(&text)
    }

    fn load_into(&mut self, path: &str) -> Result<(), (String, String)> {
        let new_core = self.load_core(path)?;
        self.core = new_core;
        self.undo_stack.clear();
        self.redo_stack.clear();
        Ok(())
    }

    pub fn save_file(&self, path: &str) -> String {
        match self.save_core(path) {
            Ok(bytes) => to_canonical_string(&obey!(
                ("bytes", Value::Number(Number::from(bytes))),
                ("ok", Value::Bool(true)),
            )),
            Err((code, message)) => to_canonical_string(&obey!(
                ("error", Value::String(code)),
                ("message", Value::String(message)),
                ("ok", Value::Bool(false)),
            )),
        }
    }

    pub fn load_file(&mut self, path: &str) -> String {
        match self.load_into(path) {
            Ok(()) => to_canonical_string(&obey!(("ok", Value::Bool(true)))),
            Err((code, message)) => to_canonical_string(&obey!(
                ("error", Value::String(code)),
                ("message", Value::String(message)),
                ("ok", Value::Bool(false)),
            )),
        }
    }

    fn handle(
        &mut self,
        cmd: &str,
        obj: &Map<String, Value>,
    ) -> Result<Value, (String, String)> {
        match cmd {
            "world.set_seed" => {
                let seed = match get_int(obj, "seed") {
                    Some(v) => v,
                    None => return err("bad_args", "seed must be an integer"),
                };
                let mut next = self.core.clone();
                next.seed = seed;
                self.commit(next);
                Ok(obey!(("seed", inum(seed))))
            }

            "tool.set" => {
                let tool = match get_string(obj, "tool") {
                    Some(s) if TOOLS.contains(&s) => s.to_string(),
                    _ => return err("bad_args", "tool must be a valid tool name"),
                };
                let mut next = self.core.clone();
                next.tool = tool.clone();
                self.commit(next);
                Ok(obey!(("tool", Value::String(tool))))
            }

            "camera.set" => {
                let target_x = match get_number(obj, "target_x") {
                    Some(v) => v,
                    None => return err("bad_args", "target_x must be a number"),
                };
                let target_z = match get_number(obj, "target_z") {
                    Some(v) => v,
                    None => return err("bad_args", "target_z must be a number"),
                };
                let distance = match get_number(obj, "distance") {
                    Some(v) => v.clamp(20.0, 2000.0),
                    None => return err("bad_args", "distance must be a number"),
                };
                let yaw = match get_number(obj, "yaw") {
                    Some(v) => v,
                    None => return err("bad_args", "yaw must be a number"),
                };
                let pitch = match get_number(obj, "pitch") {
                    Some(v) => v.clamp(5.0, 89.0),
                    None => return err("bad_args", "pitch must be a number"),
                };
                let mut next = self.core.clone();
                next.camera = Camera {
                    distance,
                    pitch,
                    target_x,
                    target_z,
                    yaw,
                };
                let cam = next.camera_value();
                self.commit(next);
                Ok(obey!(("camera", cam)))
            }

            "camera.orbit" => {
                let yaw_delta = match get_number(obj, "yaw_delta") {
                    Some(v) => v,
                    None => return err("bad_args", "yaw_delta must be a number"),
                };
                let pitch_delta = match get_number(obj, "pitch_delta") {
                    Some(v) => v,
                    None => return err("bad_args", "pitch_delta must be a number"),
                };
                let new_yaw = self.core.camera.yaw + yaw_delta;
                if !new_yaw.is_finite() {
                    return err("bad_args", "yaw overflow");
                }
                let new_pitch = (self.core.camera.pitch + pitch_delta).clamp(5.0, 89.0);
                let mut next = self.core.clone();
                next.camera.yaw = new_yaw;
                next.camera.pitch = new_pitch;
                let cam = next.camera_value();
                self.commit(next);
                Ok(obey!(("camera", cam)))
            }

            "camera.pan" => {
                let dx = match get_number(obj, "dx") {
                    Some(v) => v,
                    None => return err("bad_args", "dx must be a number"),
                };
                let dz = match get_number(obj, "dz") {
                    Some(v) => v,
                    None => return err("bad_args", "dz must be a number"),
                };
                let new_x = self.core.camera.target_x + dx;
                let new_z = self.core.camera.target_z + dz;
                if !new_x.is_finite() || !new_z.is_finite() {
                    return err("bad_args", "target overflow");
                }
                let mut next = self.core.clone();
                next.camera.target_x = new_x;
                next.camera.target_z = new_z;
                let cam = next.camera_value();
                self.commit(next);
                Ok(obey!(("camera", cam)))
            }

            "camera.zoom" => {
                let distance = match get_number(obj, "distance") {
                    Some(v) => v.clamp(20.0, 2000.0),
                    None => return err("bad_args", "distance must be a number"),
                };
                let mut next = self.core.clone();
                next.camera.distance = distance;
                let cam = next.camera_value();
                self.commit(next);
                Ok(obey!(("camera", cam)))
            }

            "camera.focus" => {
                if let Some(id) = obj.get("id") {
                    let valid = match id {
                        Value::String(_) => true,
                        Value::Number(n) => is_json_integer(n),
                        _ => false,
                    };
                    if !valid {
                        return err("bad_args", "id must be a string or integer");
                    }
                }
                err("no_selection", "nothing is selectable in P0.1")
            }

            "select.clear" => {
                let mut next = self.core.clone();
                next.selection = Value::Null;
                self.commit(next);
                Ok(obey!(("selection", Value::Null)))
            }

            "select.set" => {
                match obj.get("id") {
                    Some(Value::String(_)) => {}
                    Some(Value::Number(n)) if is_json_integer(n) => {}
                    _ => return err("bad_args", "id must be a string or integer"),
                }
                err("not_found", "no object with that id")
            }

            "select.area" => {
                for key in ["x0", "z0", "x1", "z1"] {
                    if get_number(obj, key).is_none() {
                        return err("bad_args", format!("{} must be a number", key));
                    }
                }
                err("not_found", "no objects in area")
            }

            "timeline.play" => {
                let mut next = self.core.clone();
                next.playing = true;
                self.commit(next);
                Ok(obey!(("playing", Value::Bool(true))))
            }

            "timeline.pause" => {
                let mut next = self.core.clone();
                next.playing = false;
                self.commit(next);
                Ok(obey!(("playing", Value::Bool(false))))
            }

            "timeline.speed" => {
                let x = match obj.get("x") {
                    Some(Value::Number(n)) if is_json_integer(n) => match n.as_i64() {
                        Some(v) => v,
                        None => {
                            return err("bad_speed", "speed must be 1, 4 or 8");
                        }
                    },
                    _ => return err("bad_args", "x must be an integer"),
                };
                if !SPEEDS.contains(&x) {
                    return err("bad_speed", "speed must be 1, 4 or 8");
                }
                let mut next = self.core.clone();
                next.speed = x;
                self.commit(next);
                Ok(obey!(("speed", inum(x))))
            }

            "timeline.step" => {
                if self.core.playing {
                    return err("timeline_playing", "pause the timeline before stepping");
                }
                let days = if obj.contains_key("days") {
                    match get_int(obj, "days") {
                        Some(v) if v >= 1 => v,
                        _ => return err("bad_args", "days must be an integer >= 1"),
                    }
                } else {
                    1
                };
                let new_day = match self.core.day.checked_add(days) {
                    Some(v) if v >= 0 => v,
                    _ => return err("bad_args", "day overflow"),
                };
                let mut next = self.core.clone();
                next.day = new_day;
                let date = day_to_date(new_day);
                self.commit(next);
                Ok(obey!(("date", Value::String(date)), ("day", inum(new_day))))
            }

            "timeline.set_day" => {
                let day = match get_int(obj, "day") {
                    Some(v) if v >= 0 => v,
                    _ => return err("bad_args", "day must be an integer >= 0"),
                };
                let mut next = self.core.clone();
                next.day = day;
                let date = day_to_date(day);
                self.commit(next);
                Ok(obey!(("date", Value::String(date)), ("day", inum(day))))
            }

            "undo" => {
                let undone;
                if let Some(prev) = self.undo_stack.pop() {
                    self.redo_stack.push(self.core.clone());
                    self.core = prev;
                    undone = true;
                } else {
                    undone = false;
                }
                Ok(obey!(
                    ("redo", inum(self.redo_stack.len() as i64)),
                    ("undo", inum(self.undo_stack.len() as i64)),
                    ("undone", Value::Bool(undone)),
                ))
            }

            "redo" => {
                let redone;
                if let Some(next) = self.redo_stack.pop() {
                    self.undo_stack.push(self.core.clone());
                    self.core = next;
                    redone = true;
                } else {
                    redone = false;
                }
                Ok(obey!(
                    ("redo", inum(self.redo_stack.len() as i64)),
                    ("redone", Value::Bool(redone)),
                    ("undo", inum(self.undo_stack.len() as i64)),
                ))
            }

            "budget.get" => Ok(obey!(("mode", Value::String(String::from("unlimited"))))),

            "save" => {
                let path = match obj.get("path") {
                    None => String::from(DEFAULT_SAVE_PATH),
                    Some(Value::String(s)) if !s.is_empty() => s.clone(),
                    _ => return err("bad_args", "path must be a non-empty string"),
                };
                match self.save_core(&path) {
                    Ok(bytes) => Ok(obey!(
                        ("bytes", Value::Number(Number::from(bytes))),
                        ("path", Value::String(path)),
                    )),
                    Err((code, message)) => Err((code, message)),
                }
            }

            "load" => {
                let path = match obj.get("path") {
                    None => String::from(DEFAULT_SAVE_PATH),
                    Some(Value::String(s)) if !s.is_empty() => s.clone(),
                    _ => return err("bad_args", "path must be a non-empty string"),
                };
                self.load_into(&path)?;
                Ok(obey!(("path", Value::String(path))))
            }

            "render.measure" => {
                let frames = if obj.contains_key("frames") {
                    match get_int(obj, "frames") {
                        Some(v) if (1..=100_000).contains(&v) => v,
                        _ => return err("bad_args", "frames must be an integer in 1..=100000"),
                    }
                } else {
                    30
                };
                Ok(obey!(("frames", inum(frames))))
            }

            _ => err("unknown_cmd", format!("unknown command: {}", cmd)),
        }
    }

    pub fn dispatch(&mut self, cmd_json: &str) -> String {
        let parsed: Value = match serde_json::from_str(cmd_json) {
            Ok(v) => v,
            Err(_) => return error_reply("", "bad_args", "invalid JSON command"),
        };
        let obj = match parsed {
            Value::Object(o) => o,
            _ => return error_reply("", "bad_args", "command must be a JSON object"),
        };
        let cmd = match obj.get("cmd") {
            Some(Value::String(s)) => s.clone(),
            _ => return error_reply("", "bad_args", "missing or non-string cmd"),
        };
        self.last_cmd = cmd.clone();
        match self.handle(&cmd, &obj) {
            Ok(result) => success_reply(&cmd, result),
            Err((code, message)) => error_reply(&cmd, &code, &message),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn date_epoch_and_known_days() {
        assert_eq!(day_to_date(0), "2026-01-01");
        assert_eq!(day_to_date(31), "2026-02-01");
        assert_eq!(day_to_date(59), "2026-03-01");
        assert_eq!(day_to_date(789), "2028-02-29");
        assert_eq!(day_to_date(790), "2028-03-01");
    }
}
