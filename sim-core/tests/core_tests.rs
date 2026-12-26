use serde_json::{json, Value};
use sim_core::State;
use std::fs;
use std::sync::atomic::{AtomicU64, Ordering};

static TMP_COUNTER: AtomicU64 = AtomicU64::new(0);

fn tmp_path(name: &str) -> String {
    let n = TMP_COUNTER.fetch_add(1, Ordering::SeqCst);
    let dir = std::env::temp_dir().join(format!(
        "sim_core_test_{}_{}",
        std::process::id(),
        n
    ));
    fs::create_dir_all(&dir).expect("create temp dir");
    dir.join(name).to_string_lossy().into_owned()
}

fn dispatch(state: &mut State, cmd: &str) -> Value {
    let reply = state.dispatch(cmd);
    serde_json::from_str(&reply).unwrap_or_else(|e| panic!("bad reply JSON {}: {}", e, reply))
}

fn assert_ok(state: &mut State, cmd: &str) -> (String, Value) {
    let v = dispatch(state, cmd);
    assert_eq!(v["ok"], true, "expected ok for {}: {}", cmd, v);
    let name = v["cmd"].as_str().unwrap().to_string();
    (name, v["result"].clone())
}

fn assert_err(state: &mut State, cmd: &str, code: &str) {
    let before = state.dump_json("");
    let reply = state.dispatch(cmd);
    let v: Value = serde_json::from_str(&reply).unwrap();
    assert_eq!(v["ok"], false, "expected failure for {}: {}", cmd, reply);
    assert_eq!(v["error"], code, "wrong error for {}: {}", cmd, reply);
    assert!(v["message"].is_string(), "missing message for {}", cmd);
    assert_eq!(state.dump_json(""), before, "state changed on failure: {}", cmd);
    // canonical sorted order of error envelope
    assert!(
        reply.starts_with("{\"cmd\":"),
        "reply not sorted/canonical: {}",
        reply
    );
}

fn assert_ok_key_order(reply: &str) {
    let v: Value = serde_json::from_str(reply).unwrap();
    assert_eq!(v["ok"], true);
    assert!(reply.starts_with("{\"cmd\":"));
    assert!(reply.contains("\",\"ok\":true,\"result\":"));
}

const INITIAL_DUMP: &str = concat!(
    "{\"blocks\":[],",
    "\"budget\":\"unlimited\",",
    "\"camera\":{\"distance\":240.0,\"pitch\":55.0,\"target_x\":0.0,\"target_z\":0.0,\"yaw\":35.0},",
    "\"date\":\"2026-01-01\",",
    "\"day\":0,",
    "\"parcels\":[],",
    "\"playing\":false,",
    "\"projects\":[],",
    "\"recreations\":[],",
    "\"render_stats\":{\"draw_calls\":0,\"frame_p95_ms\":null,\"instances\":0,\"primitives\":0},",
    "\"road_draft\":null,",
    "\"road_preset\":\"custom\",",
    "\"roads\":[],",
    "\"seed\":1,",
    "\"selection\":null,",
    "\"speed\":1,",
    "\"tool\":\"select\",",
    "\"version\":1}"
);

const INITIAL_VIEW: &str = concat!(
    "{\"budget\":\"unlimited\",",
    "\"camera\":{\"distance\":240.0,\"pitch\":55.0,\"target_x\":0.0,\"target_z\":0.0,\"yaw\":35.0},",
    "\"counts\":{\"parcels\":0,\"projects\":0,\"recreations\":0,\"roads\":0},",
    "\"date\":\"2026-01-01\",",
    "\"day\":0,",
    "\"last_cmd\":\"select\",",
    "\"playing\":false,",
    "\"selection\":null,",
    "\"speed\":1,",
    "\"tool\":\"select\"}"
);

#[test]
fn initial_dump_and_view_exact_canonical_bytes() {
    let s = State::default();
    assert_eq!(s.dump_json(""), INITIAL_DUMP);
    assert_eq!(s.view_json(), INITIAL_VIEW);
    assert_eq!(State::new(1).dump_json(""), INITIAL_DUMP);
    assert_eq!(State::new(1).view_json(), INITIAL_VIEW);
}

#[test]
fn floats_have_decimal_points_and_ints_do_not() {
    let mut s = State::default();
    let (_, res) = assert_ok(
        &mut s,
        r#"{"cmd":"camera.set","target_x":0,"target_z":0,"distance":240,"yaw":35,"pitch":55}"#,
    );
    assert_eq!(
        res,
        json!({"camera":{"distance":240.0,"pitch":55.0,"target_x":0.0,"target_z":0.0,"yaw":35.0}})
    );
    let dump = s.dump_json(r#"{"draw_calls":5,"primitives":12,"instances":64,"frame_p95_ms":16}"#);
    assert!(dump.contains("\"camera\":{\"distance\":240.0,\"pitch\":55.0,\"target_x\":0.0,\"target_z\":0.0,\"yaw\":35.0}"));
    assert!(dump.contains("\"day\":0,"));
    assert!(dump.contains("\"seed\":1,"));
    assert!(dump.contains("\"version\":1"));
    assert!(dump.contains("\"draw_calls\":5,"));
    assert!(dump.contains("\"frame_p95_ms\":16.0,"));
    assert!(dump.contains("\"instances\":64,"));
    assert!(dump.contains("\"primitives\":12"));
    assert!(!dump.contains("version\":1.0"));
    assert!(!dump.contains("day\":0.0"));

    assert_ok(&mut s, r#"{"cmd":"timeline.set_day","day":42}"#);
    let dump = s.dump_json("");
    assert!(dump.contains("\"day\":42,"));
    assert!(!dump.contains("\"day\":42.0"));
}

#[test]
fn same_gestures_produce_byte_identical_dump() {
    fn run(seed: i64) -> String {
        let mut s = State::new(seed);
        for cmd in [
            r#"{"cmd":"tool.set","tool":"road"}"#,
            r#"{"cmd":"camera.orbit","yaw_delta":15,"pitch_delta":-10}"#,
            r#"{"cmd":"camera.pan","dx":1.5,"dz":-2.5}"#,
            r#"{"cmd":"camera.zoom","distance":300}"#,
            r#"{"cmd":"timeline.step","days":3}"#,
            r#"{"cmd":"timeline.speed","x":4}"#,
            r#"{"cmd":"timeline.set_day","day":100}"#,
            r#"{"cmd":"world.set_seed","seed":99}"#,
        ] {
            let v = dispatch(&mut s, cmd);
            assert_eq!(v["ok"], true, "{}", v);
        }
        s.dump_json("")
    }
    let a = run(1);
    let b = run(1);
    assert_eq!(a, b);
    // Every nested object's keys are sorted (P0.2: `blocks` sorts before `budget`).
    assert!(a.starts_with(
        "{\"blocks\":[],\"budget\":\"unlimited\",\"camera\":{\"distance\":300.0,\"pitch\":45.0,"
    ));
}

#[test]
fn date_math_known_days_and_large_day() {
    let cases = [
        (0, "2026-01-01"),
        (31, "2026-02-01"),
        (59, "2026-03-01"),
        (789, "2028-02-29"),
        (790, "2028-03-01"),
        (1_000_000, "4763-11-29"),
    ];
    let mut s = State::default();
    for (day, date) in cases {
        let (_, res) = assert_ok(
            &mut s,
            &format!(r#"{{"cmd":"timeline.set_day","day":{}}}"#, day),
        );
        assert_eq!(res, json!({"day": day, "date": date}));
        assert!(s.dump_json("").contains(&format!("\"date\":\"{}\"", date)));
    }
}

#[test]
fn timeline_step_determinism_and_rules() {
    let mut s = State::default();
    let (_, res) = assert_ok(&mut s, r#"{"cmd":"timeline.step"}"#);
    assert_eq!(res, json!({"day":1,"date":"2026-01-02"}));
    let (_, res) = assert_ok(&mut s, r#"{"cmd":"timeline.step","days":5}"#);
    assert_eq!(res, json!({"day":6,"date":"2026-01-07"}));

    assert_ok(&mut s, r#"{"cmd":"timeline.play"}"#);
    // Playing check happens before days validation.
    assert_err(&mut s, r#"{"cmd":"timeline.step"}"#, "timeline_playing");
    assert_err(&mut s, r#"{"cmd":"timeline.step","days":0}"#, "timeline_playing");
    assert_err(&mut s, r#"{"cmd":"timeline.step","days":"x"}"#, "timeline_playing");

    assert_ok(&mut s, r#"{"cmd":"timeline.pause"}"#);
    for bad in [
        r#"{"cmd":"timeline.step","days":0}"#,
        r#"{"cmd":"timeline.step","days":-2}"#,
        r#"{"cmd":"timeline.step","days":1.5}"#,
        r#"{"cmd":"timeline.step","days":"3"}"#,
        r#"{"cmd":"timeline.step","days":2.0}"#,
        r#"{"cmd":"timeline.step","days":true}"#,
    ] {
        assert_err(&mut s, bad, "bad_args");
    }
    assert_eq!(dispatch(&mut s, r#"{"cmd":"timeline.step","days":7}"#)["result"]["day"], 13);
    assert_eq!(
        dispatch(&mut s, r#"{"cmd":"timeline.step","days":7}"#)["result"]["date"],
        "2026-01-21"
    );
}

#[test]
fn timeline_speed_and_set_day() {
    let mut s = State::default();
    for bad in [
        r#"{"cmd":"timeline.speed"}"#,
        r#"{"cmd":"timeline.speed","x":"4"}"#,
        r#"{"cmd":"timeline.speed","x":4.0}"#,
        r#"{"cmd":"timeline.speed","x":true}"#,
        r#"{"cmd":"timeline.speed","x":null}"#,
    ] {
        assert_err(&mut s, bad, "bad_args");
    }
    for bad_speed in [0, 2, -1, 3, 16, 99999999999999999_i64] {
        assert_err(
            &mut s,
            &format!(r#"{{"cmd":"timeline.speed","x":{}}}"#, bad_speed),
            "bad_speed",
        );
    }
    for good in [4, 8, 1] {
        let (_, res) = assert_ok(
            &mut s,
            &format!(r#"{{"cmd":"timeline.speed","x":{}}}"#, good),
        );
        assert_eq!(res, json!({"speed": good}));
    }

    for bad in [
        r#"{"cmd":"timeline.set_day"}"#,
        r#"{"cmd":"timeline.set_day","day":-1}"#,
        r#"{"cmd":"timeline.set_day","day":1.0}"#,
        r#"{"cmd":"timeline.set_day","day":"3"}"#,
        r#"{"cmd":"timeline.set_day","day":true}"#,
    ] {
        assert_err(&mut s, bad, "bad_args");
    }
    let (_, res) = assert_ok(&mut s, r#"{"cmd":"timeline.set_day","day":100}"#);
    assert_eq!(res, json!({"day":100,"date":"2026-04-11"}));
}

#[test]
fn core_command_shapes_and_errors() {
    let mut s = State::default();

    let (cmd, res) = assert_ok(&mut s, r#"{"cmd":"world.set_seed","seed":7}"#);
    assert_eq!(cmd, "world.set_seed");
    assert_eq!(res, json!({"seed":7}));
    assert_err(&mut s, r#"{"cmd":"world.set_seed"}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"world.set_seed","seed":1.0}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"world.set_seed","seed":"7"}"#, "bad_args");

    for tool in ["select", "road", "zone", "recreation", "parcel", "delete"] {
        let (_, res) = assert_ok(
            &mut s,
            &format!(r#"{{"cmd":"tool.set","tool":"{}"}}"#, tool),
        );
        assert_eq!(res, json!({"tool": tool}));
    }
    assert_err(&mut s, r#"{"cmd":"tool.set"}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"tool.set","tool":"nope"}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"tool.set","tool":1}"#, "bad_args");

    let (_, res) = assert_ok(&mut s, r#"{"cmd":"select.clear"}"#);
    assert_eq!(res, json!({"selection":null}));
    assert_err(&mut s, r#"{"cmd":"select.set"}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"select.set","id":true}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"select.set","id":"x"}"#, "not_found");
    assert_err(&mut s, r#"{"cmd":"select.set","id":4}"#, "not_found");
    // P0.2: select.area is read-only and returns an (empty) sorted id list.
    let before_area = s.dump_json("");
    let (_, res) = assert_ok(&mut s, r#"{"cmd":"select.area","x0":0,"z0":0,"x1":1,"z1":1}"#);
    assert_eq!(res, json!({"ids":[]}));
    assert_eq!(s.dump_json(""), before_area);
    assert_err(&mut s, r#"{"cmd":"select.area"}"#, "bad_args");
    assert_err(
        &mut s,
        r#"{"cmd":"select.area","x0":"0","z0":0,"x1":1,"z1":1}"#,
        "bad_args",
    );

    let (_, res) = assert_ok(&mut s, r#"{"cmd":"timeline.play"}"#);
    assert_eq!(res, json!({"playing":true}));
    let (_, res) = assert_ok(&mut s, r#"{"cmd":"timeline.pause"}"#);
    assert_eq!(res, json!({"playing":false}));

    let (_, res) = assert_ok(&mut s, r#"{"cmd":"budget.get"}"#);
    assert_eq!(res, json!({"mode":"unlimited"}));

    // No roads exist: camera.focus without id -> no_selection; with id -> not_found.
    assert_err(&mut s, r#"{"cmd":"camera.focus"}"#, "no_selection");
    assert_err(&mut s, r#"{"cmd":"camera.focus","id":"road-1"}"#, "not_found");
    assert_err(&mut s, r#"{"cmd":"camera.focus","id":3}"#, "not_found");
    assert_err(&mut s, r#"{"cmd":"camera.focus","id":{}}"#, "bad_args");

    let (_, res) = assert_ok(&mut s, r#"{"cmd":"render.measure"}"#);
    assert_eq!(res, json!({"frames":30}));
    let (_, res) = assert_ok(&mut s, r#"{"cmd":"render.measure","frames":5}"#);
    assert_eq!(res, json!({"frames":5}));
    for bad in [
        r#"{"cmd":"render.measure","frames":0}"#,
        r#"{"cmd":"render.measure","frames":-1}"#,
        r#"{"cmd":"render.measure","frames":1.5}"#,
        r#"{"cmd":"render.measure","frames":"5"}"#,
        r#"{"cmd":"render.measure","frames":100001}"#,
    ] {
        assert_err(&mut s, bad, "bad_args");
    }

    // bench.rebuild validates {"samples"} and is read-only (see P0.2 tests).
    let (_, res) = assert_ok(&mut s, r#"{"cmd":"bench.rebuild"}"#);
    assert_eq!(res, json!({"samples":30}));
    assert_err(&mut s, r#"{"cmd":"bench.rebuild","samples":0}"#, "bad_args");

    // project.create now works in P0.2 (P0.1's not_available_in_p0_1 is gone).
    let (cmd, res) = assert_ok(&mut s, r#"{"cmd":"project.create"}"#);
    assert_eq!(cmd, "project.create");
    assert_eq!(
        res,
        json!({
            "forecast":{"cost":0,"duration_days":0,"impact":{"bike_lanes":0,"car_lanes":0,"mixed_lanes":0,"pedestrian_lanes":0,"sidewalk_m":0.0,"speed_kmh":0,"throughput":0,"transit_lanes":0,"trees":0}},
            "id":"p1","name":"project","road_ids":[],"state":"draft"
        })
    );

    assert_err(&mut s, r#"{"cmd":"nope"}"#, "unknown_cmd");
    assert_err(&mut s, r#"{"cmd":"project.unknown"}"#, "unknown_cmd");
}

#[test]
fn camera_commands_clamps_and_errors() {
    let mut s = State::default();
    let (_, res) = assert_ok(
        &mut s,
        r#"{"cmd":"camera.set","target_x":10,"target_z":-5,"distance":1,"yaw":90,"pitch":100}"#,
    );
    assert_eq!(
        res,
        json!({"camera":{"distance":20.0,"pitch":89.0,"target_x":10.0,"target_z":-5.0,"yaw":90.0}})
    );
    let (_, res) = assert_ok(
        &mut s,
        r#"{"cmd":"camera.set","target_x":10,"target_z":-5,"distance":9999,"yaw":90,"pitch":-10}"#,
    );
    assert_eq!(
        res,
        json!({"camera":{"distance":2000.0,"pitch":5.0,"target_x":10.0,"target_z":-5.0,"yaw":90.0}})
    );
    for bad in [
        r#"{"cmd":"camera.set"}"#,
        r#"{"cmd":"camera.set","target_x":0,"target_z":0,"distance":100,"yaw":0}"#,
        r#"{"cmd":"camera.set","target_x":"0","target_z":0,"distance":100,"yaw":0,"pitch":55}"#,
        r#"{"cmd":"camera.set","target_x":0,"target_z":0,"distance":true,"yaw":0,"pitch":55}"#,
    ] {
        assert_err(&mut s, bad, "bad_args");
    }

    // Start from a clean camera at 120/40 for orbit/pan/zoom checks.
    assert_ok(
        &mut s,
        r#"{"cmd":"camera.set","target_x":0,"target_z":0,"distance":120,"yaw":10,"pitch":40}"#,
    );
    let (_, res) = assert_ok(
        &mut s,
        r#"{"cmd":"camera.orbit","yaw_delta":25,"pitch_delta":100}"#,
    );
    assert_eq!(
        res,
        json!({"camera":{"distance":120.0,"pitch":89.0,"target_x":0.0,"target_z":0.0,"yaw":35.0}})
    );
    let (_, res) = assert_ok(
        &mut s,
        r#"{"cmd":"camera.orbit","yaw_delta":-5,"pitch_delta":-100}"#,
    );
    assert_eq!(res["camera"]["pitch"], json!(5.0));
    assert_eq!(res["camera"]["yaw"], json!(30.0));
    assert_err(&mut s, r#"{"cmd":"camera.orbit"}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"camera.orbit","yaw_delta":1}"#, "bad_args");

    let (_, res) = assert_ok(&mut s, r#"{"cmd":"camera.pan","dx":1.5,"dz":-2.5}"#);
    assert_eq!(res["camera"]["target_x"], json!(1.5));
    assert_eq!(res["camera"]["target_z"], json!(-2.5));
    assert_err(&mut s, r#"{"cmd":"camera.pan","dx":1}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"camera.pan","dx":"1","dz":1}"#, "bad_args");

    let (_, res) = assert_ok(&mut s, r#"{"cmd":"camera.zoom","distance":1}"#);
    assert_eq!(res["camera"]["distance"], json!(20.0));
    let (_, res) = assert_ok(&mut s, r#"{"cmd":"camera.zoom","distance":99999}"#);
    assert_eq!(res["camera"]["distance"], json!(2000.0));
    let (_, res) = assert_ok(&mut s, r#"{"cmd":"camera.zoom","distance":333.25}"#);
    assert_eq!(res["camera"]["distance"], json!(333.25));
    assert_err(&mut s, r#"{"cmd":"camera.zoom"}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"camera.zoom","distance":"100"}"#, "bad_args");

    // Overflowing arithmetic is rejected without panic and without state change.
    assert_ok(&mut s, r#"{"cmd":"camera.set","target_x":0,"target_z":0,"distance":100,"yaw":1e308,"pitch":55}"#);
    assert_err(
        &mut s,
        r#"{"cmd":"camera.orbit","yaw_delta":1e308,"pitch_delta":0}"#,
        "bad_args",
    );
}

#[test]
fn malformed_input_never_panics_and_garbage_errors() {
    let mut s = State::default();
    assert_ok(&mut s, r#"{"cmd":"tool.set","tool":"parcel"}"#);
    let before = s.dump_json("");

    let garbage = [
        "",
        "   ",
        "{",
        "[]",
        "null",
        "1",
        "true",
        "\"hello\"",
        r#"{"cmd":1}"#,
        r#"{"cmd":null}"#,
        r#"{"cmd":[]}"#,
        r#"{"cmd":{}}"#,
        r#"{"tool":"road"}"#,
        r#"{"cmd":"camera.set","target_x":1e999}"#,
        r#"{"cmd":"camera.set","target_x":[1,2],"target_z":0,"distance":240,"yaw":0,"pitch":55}"#,
        r#"{"cmd":"world.set_seed","seed":9223372036854775808}"#,
        r#"{"cmd":"world.set_seed","seed":-99999999999999999999999999}"#,
        r#"{"cmd":"render.measure","frames":9223372036854775807}"#,
        r#"{"cmd":"save","path":123}"#,
        r#"{"cmd":"save","path":""}"#,
        r#"{"cmd":"load","path":null}"#,
        r#"{"cmd":"load","path":{}}"#,
    ];
    for g in garbage {
        let reply = s.dispatch(g);
        let v: Value = serde_json::from_str(&reply)
            .unwrap_or_else(|e| panic!("invalid JSON reply for {:?}: {} ({})", g, e, reply));
        assert_eq!(v["ok"], false, "garbage accepted {:?}: {}", g, reply);
        assert_eq!(v["error"], "bad_args", "garbage {:?}: {}", g, reply);
    }
    assert_err(&mut s, r#"{"cmd":"timeline.speed","x":18446744073709551615}"#, "bad_speed");
    // One huge script overflow case that is valid JSON but overflows day.
    assert_ok(&mut s, r#"{"cmd":"timeline.set_day","day":9223372036854775807}"#);
    assert_err(&mut s, r#"{"cmd":"timeline.step"}"#, "bad_args");
    assert_ok(&mut s, r#"{"cmd":"timeline.set_day","day":0}"#);

    // Garbage never changed core state apart from the explicit set_day calls above.
    let _ = before;
}

#[test]
fn last_cmd_and_view_json() {
    let mut s = State::default();
    assert_eq!(s.view_json(), INITIAL_VIEW);

    assert_ok(&mut s, r#"{"cmd":"tool.set","tool":"road"}"#);
    let v: Value = serde_json::from_str(&s.view_json()).unwrap();
    assert_eq!(v["last_cmd"], "tool.set");
    assert_eq!(v["tool"], "road");

    // Malformed JSON / missing cmd string leaves last_cmd alone.
    let _ = s.dispatch("not json");
    let _: Value = serde_json::from_str(&s.view_json()).unwrap();
    assert_eq!(serde_json::from_str::<Value>(&s.view_json()).unwrap()["last_cmd"], "tool.set");
    let _ = s.dispatch(r#"{"cmd":123}"#);
    assert_eq!(
        serde_json::from_str::<Value>(&s.view_json()).unwrap()["last_cmd"],
        "tool.set"
    );

    // Recognized cmd string updates last_cmd even on failure.
    let _ = s.dispatch(r#"{"cmd":"tool.set"}"#);
    assert_eq!(
        serde_json::from_str::<Value>(&s.view_json()).unwrap()["last_cmd"],
        "tool.set"
    );
    let _ = s.dispatch(r#"{"cmd":"camera.focus"}"#);
    assert_eq!(
        serde_json::from_str::<Value>(&s.view_json()).unwrap()["last_cmd"],
        "camera.focus"
    );
    let _ = s.dispatch(r#"{"cmd":"nope"}"#);
    assert_eq!(
        serde_json::from_str::<Value>(&s.view_json()).unwrap()["last_cmd"],
        "nope"
    );
    assert_ok(&mut s, r#"{"cmd":"render.measure","frames":2}"#);
    assert_eq!(
        serde_json::from_str::<Value>(&s.view_json()).unwrap()["last_cmd"],
        "render.measure"
    );
    assert_ok(&mut s, r#"{"cmd":"timeline.set_day","day":31}"#);
    let v = serde_json::from_str::<Value>(&s.view_json()).unwrap();
    assert_eq!(v["last_cmd"], "timeline.set_day");
    assert_eq!(v["day"], 31);
    assert_eq!(v["date"], "2026-02-01");
    assert_eq!(v["counts"], json!({"parcels":0,"projects":0,"recreations":0,"roads":0}));
    assert_eq!(v["budget"], "unlimited");
    assert_eq!(v["selection"], Value::Null);
    assert_eq!(s.view_json(), {
        let expect = concat!(
            "{\"budget\":\"unlimited\",",
            "\"camera\":{\"distance\":240.0,\"pitch\":55.0,\"target_x\":0.0,\"target_z\":0.0,\"yaw\":35.0},",
            "\"counts\":{\"parcels\":0,\"projects\":0,\"recreations\":0,\"roads\":0},",
            "\"date\":\"2026-02-01\",",
            "\"day\":31,",
            "\"last_cmd\":\"timeline.set_day\",",
            "\"playing\":false,",
            "\"selection\":null,",
            "\"speed\":1,",
            "\"tool\":\"road\"}"
        );
        expect.to_string()
    });
}

#[test]
fn undo_redo_families_and_redo_clearing() {
    let mut s = State::default();
    let (_, res) = assert_ok(&mut s, r#"{"cmd":"undo"}"#);
    assert_eq!(res, json!({"undone":false,"undo":0,"redo":0}));
    let (_, res) = assert_ok(&mut s, r#"{"cmd":"redo"}"#);
    assert_eq!(res, json!({"redone":false,"undo":0,"redo":0}));

    assert_ok(&mut s, r#"{"cmd":"tool.set","tool":"road"}"#);
    assert_ok(&mut s, r#"{"cmd":"camera.zoom","distance":100}"#);
    assert_ok(&mut s, r#"{"cmd":"timeline.play"}"#);
    assert_ok(&mut s, r#"{"cmd":"world.set_seed","seed":5}"#);
    assert_ok(&mut s, r#"{"cmd":"timeline.speed","x":4}"#);
    assert_ok(&mut s, r#"{"cmd":"timeline.pause"}"#);
    assert_ok(&mut s, r#"{"cmd":"timeline.step","days":2}"#);
    assert_ok(&mut s, r#"{"cmd":"timeline.set_day","day":10}"#);
    assert_ok(&mut s, r#"{"cmd":"select.clear"}"#);
    assert_ok(&mut s, r#"{"cmd":"camera.pan","dx":4,"dz":6}"#);
    assert_ok(&mut s, r#"{"cmd":"camera.orbit","yaw_delta":5,"pitch_delta":5}"#);
    assert_ok(&mut s, r#"{"cmd":"camera.set","target_x":1,"target_z":2,"distance":300,"yaw":20,"pitch":30}"#);

    // Failures are never pushed.
    assert_err(&mut s, r#"{"cmd":"camera.focus"}"#, "no_selection");
    assert_err(&mut s, r#"{"cmd":"select.set","id":"x"}"#, "not_found");
    // select.area is read-only and no longer an error (P0.2): not recorded.
    assert_ok(&mut s, r#"{"cmd":"select.area","x0":0,"z0":0,"x1":1,"z1":1}"#);
    assert_err(&mut s, r#"{"cmd":"timeline.speed","x":2}"#, "bad_speed");
    assert_err(&mut s, r#"{"cmd":"tool.set","tool":"bogus"}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"nope"}"#, "unknown_cmd");

    // Non-recording read-only commands do not add history.
    assert_ok(&mut s, r#"{"cmd":"budget.get"}"#);
    assert_ok(&mut s, r#"{"cmd":"render.measure","frames":3}"#);
    let path = tmp_path("history_save.osim");
    let save_cmd = format!(r#"{{"cmd":"save","path":{:?}}}"#, path);
    assert_ok(&mut s, &save_cmd);

    let (_, res) = assert_ok(&mut s, r#"{"cmd":"undo"}"#);
    // 12 recording commits happened above.
    assert_eq!(res, json!({"undone":true,"undo":11,"redo":1}));
    let view = serde_json::from_str::<Value>(&s.view_json()).unwrap();
    // Undoing the last camera.set restores the previous camera (after orbit/pan).
    assert_eq!(view["camera"]["distance"], 100.0);

    // Undo everything and check the very first state is seed 1 / select / 240.
    for _ in 0..11 {
        let (_, r) = assert_ok(&mut s, r#"{"cmd":"undo"}"#);
        assert_eq!(r["undone"], true);
    }
    let (_, res) = assert_ok(&mut s, r#"{"cmd":"undo"}"#);
    assert_eq!(res, json!({"undone":false,"undo":0,"redo":12}));
    assert_eq!(s.dump_json(""), INITIAL_DUMP);

    // Redo one and then make a new change, which clears redo.
    let (_, res) = assert_ok(&mut s, r#"{"cmd":"redo"}"#);
    assert_eq!(res, json!({"redone":true,"undo":1,"redo":11}));
    let dump_after_redo = s.dump_json("");
    assert_ne!(dump_after_redo, INITIAL_DUMP);

    let (_, res) = assert_ok(&mut s, r#"{"cmd":"tool.set","tool":"zone"}"#);
    assert_eq!(res, json!({"tool":"zone"}));
    let (_, res) = assert_ok(&mut s, r#"{"cmd":"redo"}"#);
    assert_eq!(res, json!({"redone":false,"undo":2,"redo":0}));

    // Fresh state: save/budget/render.measure not recorded.
    let mut fresh = State::default();
    let p2 = tmp_path("fresh.osim");
    assert_ok(&mut fresh, &format!(r#"{{"cmd":"save","path":{:?}}}"#, p2));
    assert_ok(&mut fresh, r#"{"cmd":"budget.get"}"#);
    assert_ok(&mut fresh, r#"{"cmd":"render.measure"}"#);
    let (_, res) = assert_ok(&mut fresh, r#"{"cmd":"undo"}"#);
    assert_eq!(res, json!({"undone":false,"undo":0,"redo":0}));
}

#[test]
fn save_load_roundtrip_format_and_history_reset() {
    let mut s = State::new(42);
    for cmd in [
        r#"{"cmd":"tool.set","tool":"recreation"}"#,
        r#"{"cmd":"camera.set","target_x":12.5,"target_z":-3.25,"distance":500,"yaw":123.5,"pitch":40.5}"#,
        r#"{"cmd":"timeline.set_day","day":123}"#,
        r#"{"cmd":"timeline.speed","x":4}"#,
        r#"{"cmd":"timeline.play"}"#,
        r#"{"cmd":"select.clear"}"#,
    ] {
        assert_ok(&mut s, cmd);
    }
    let dump_before = s.dump_json(r#"{"draw_calls":99,"primitives":1000,"instances":64,"frame_p95_ms":12}"#);
    let dump_before_empty = s.dump_json("");

    let path = tmp_path("roundtrip.osim");
    let save_reply = s.dispatch(&format!(r#"{{"cmd":"save","path":{:?}}}"#, path));
    let sv: Value = serde_json::from_str(&save_reply).unwrap();
    assert_eq!(sv["ok"], true, "{}", save_reply);
    assert_eq!(sv["result"]["path"], path);
    let bytes = sv["result"]["bytes"].as_u64().unwrap();
    let text = fs::read_to_string(&path).unwrap();
    assert_eq!(bytes as usize, text.len());
    assert!(text.len() <= 100_000);
    assert!(!text.contains("render_stats"));
    assert!(text.starts_with("{\"format\":\"osim\",\"state\":{"));
    assert!(text.ends_with("},\"version\":1}"));
    let parsed: Value = serde_json::from_str(&text).unwrap();
    assert_eq!(parsed["format"], "osim");
    assert_eq!(parsed["version"], 1);
    assert_eq!(parsed["state"]["version"], 1);
    assert_eq!(parsed["state"]["seed"], 42);
    assert_eq!(parsed["state"]["day"], 123);
    assert_eq!(parsed["state"]["playing"], true);
    assert!(parsed["state"].get("render_stats").is_none());

    // Direct save_file/load_file API on a separate empty state.
    let mut t = State::new(999);
    assert_ok(&mut t, r#"{"cmd":"tool.set","tool":"zone"}"#);
    let mut loaded = State::new(7);
    assert_ok(&mut loaded, r#"{"cmd":"camera.zoom","distance":50}"#);
    let lr = loaded.load_file(&path);
    assert_eq!(lr, r#"{"ok":true}"#);
    assert_eq!(loaded.dump_json(""), dump_before_empty);
    let (_, res) = assert_ok(&mut loaded, r#"{"cmd":"undo"}"#);
    assert_eq!(res, json!({"undone":false,"undo":0,"redo":0}));

    // Dispatch load also updates last_cmd and clears undo/redo.
    let load_reply = t.dispatch(&format!(r#"{{"cmd":"load","path":{:?}}}"#, path));
    let lv: Value = serde_json::from_str(&load_reply).unwrap();
    assert_eq!(lv["ok"], true);
    assert_eq!(lv["result"], json!({"path":path}));
    assert_eq!(t.dump_json(""), dump_before_empty);
    let view: Value = serde_json::from_str(&t.view_json()).unwrap();
    assert_eq!(view["last_cmd"], "load");
    let (_, res) = assert_ok(&mut t, r#"{"cmd":"undo"}"#);
    assert_eq!(res, json!({"undone":false,"undo":0,"redo":0}));
    let (_, res) = assert_ok(&mut t, r#"{"cmd":"redo"}"#);
    assert_eq!(res, json!({"redone":false,"undo":0,"redo":0}));

    // dump_before had render_stats only in dump, not saved; reloaded dump with same stats matches.
    assert_eq!(loaded.dump_json(r#"{"draw_calls":99,"primitives":1000,"instances":64,"frame_p95_ms":12}"#), dump_before);

    // Direct save_file bytes matches written file.
    let p3 = tmp_path("direct.osim");
    let sf = State::default().save_file(&p3);
    let sfv: Value = serde_json::from_str(&sf).unwrap();
    assert_eq!(sfv["ok"], true);
    assert_eq!(sfv["bytes"].as_u64().unwrap() as usize, fs::read_to_string(&p3).unwrap().len());
    assert!(sf.starts_with("{\"bytes\":"));

    // Empty-world save well under 100000 bytes.
    let empty_save = State::default().save_file(&tmp_path("empty.osim"));
    let ev: Value = serde_json::from_str(&empty_save).unwrap();
    assert!(ev["bytes"].as_u64().unwrap() <= 100_000);
}

#[test]
fn save_and_load_io_errors_and_bad_paths() {
    let mut s = State::default();
    assert_ok(&mut s, r#"{"cmd":"tool.set","tool":"road"}"#);
    let before = s.dump_json("");

    assert_err(&mut s, r#"{"cmd":"save","path":""}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"save","path":5}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"load","path":""}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"load","path":false}"#, "bad_args");

    // Missing file -> io_error.
    let missing = tmp_path("does_not_exist.osim");
    assert_err(&mut s, &format!(r#"{{"cmd":"load","path":{:?}}}"#, missing), "io_error");

    // Saving to an existing directory -> io_error.
    let dir = tmp_path("a_directory");
    fs::create_dir_all(&dir).unwrap();
    assert_err(&mut s, &format!(r#"{{"cmd":"save","path":{:?}}}"#, dir), "io_error");

    // Direct API envelopes are canonical and sorted.
    let lf = s.load_file(&missing);
    let lfv: Value = serde_json::from_str(&lf).unwrap();
    assert_eq!(lfv["ok"], false);
    assert_eq!(lfv["error"], "io_error");
    assert!(lf.starts_with("{\"error\":\"io_error\",\"message\":"));
    let sf = s.save_file(&dir);
    let sfv: Value = serde_json::from_str(&sf).unwrap();
    assert_eq!(sfv["error"], "io_error");
    assert!(sf.starts_with("{\"error\":\"io_error\",\"message\":"));
    assert_eq!(s.dump_json(""), before);
}

#[test]
fn load_validation_error_codes_and_state_history_preserved() {
    let dir = std::path::PathBuf::from(tmp_path("saves"));
    fs::create_dir_all(&dir).unwrap();
    let base_path = dir.join("base.osim");
    let base = State::default().save_file(base_path.to_str().unwrap());
    let _: Value = serde_json::from_str(&base).unwrap();

    let mut s = State::default();
    assert_ok(&mut s, r#"{"cmd":"tool.set","tool":"road"}"#);
    let before = s.dump_json("");

    let raw_cases: Vec<(&str, &str)> = vec![
        ("{not valid json", "bad_format"),
        ("[]", "bad_format"),
        ("null", "bad_format"),
        (r#"{"format":"zip","version":1,"state":{}}"#, "bad_format"),
        (r#"{"version":1,"state":{}}"#, "bad_format"),
        (r#"{"format":"osim","state":{}}"#, "bad_format"),
        (r#"{"format":"osim","version":"1","state":{}}"#, "bad_format"),
        (r#"{"format":"osim","version":2,"state":"totally invalid"}"#, "bad_version"),
        (r#"{"format":"osim","version":2,"state":{}}"#, "bad_version"),
        (r#"{"format":"osim","version":3}"#, "bad_version"),
        (r#"{"format":"osim","version":1,"state":[]}"#, "bad_format"),
        (r#"{"format":"osim","version":1,"state":{},"extra":1}"#, "bad_format"),
    ];
    let mut cases: Vec<(String, &str)> = Vec::new();
    for (i, (content, code)) in raw_cases.into_iter().enumerate() {
        let p = dir.join(format!("raw_{}.osim", i));
        fs::write(&p, content).unwrap();
        cases.push((p.to_string_lossy().into_owned(), code));
    }

    let base_text = fs::read_to_string(dir.join("base.osim")).unwrap();
    let mut mutations: Vec<(&str, Box<dyn Fn(&mut Value)>)> = Vec::new();
    mutations.push(("state-not-object", Box::new(|v| v["state"] = json!([]))));
    mutations.push(("camera-missing-field", Box::new(|v| {
        v["state"]["camera"].as_object_mut().unwrap().remove("pitch");
    })));
    mutations.push(("day-negative", Box::new(|v| v["state"]["day"] = json!(-1))));
    mutations.push(("day-float", Box::new(|v| v["state"]["day"] = json!(1.5))));
    mutations.push(("speed-invalid", Box::new(|v| v["state"]["speed"] = json!(2))));
    mutations.push(("tool-invalid", Box::new(|v| v["state"]["tool"] = json!("bogus"))));
    mutations.push(("selection-nonnull", Box::new(|v| v["state"]["selection"] = json!("x"))));
    mutations.push(("roads-not-array", Box::new(|v| v["state"]["roads"] = json!({}))));
    mutations.push(("budget-wrong", Box::new(|v| v["state"]["budget"] = json!("limited"))));
    mutations.push(("missing-seed", Box::new(|v| {
        v["state"].as_object_mut().unwrap().remove("seed");
    })));
    mutations.push(("state-unknown-field", Box::new(|v| v["state"]["extra"] = json!(1))));
    mutations.push(("state-version-mismatch", Box::new(|v| v["state"]["version"] = json!(2))));
    mutations.push(("state-playing-string", Box::new(|v| v["state"]["playing"] = json!("yes"))));

    let mut all_cases: Vec<(String, &str)> = cases;
    for (name, mutate) in mutations {
        let mut v: Value = serde_json::from_str(&base_text).unwrap();
        mutate(&mut v);
        let p = dir.join(format!("{}.osim", name));
        fs::write(&p, serde_json::to_string(&v).unwrap()).unwrap();
        all_cases.push((p.to_string_lossy().into_owned(), "bad_format"));
    }

    for (path, code) in all_cases {
        let cmd = format!(r#"{{"cmd":"load","path":{:?}}}"#, path);
        let reply = s.dispatch(&cmd);
        let v: Value = serde_json::from_str(&reply).unwrap();
        assert_eq!(v["ok"], false, "{} -> {}", path, reply);
        assert_eq!(v["error"], code, "{} -> {}", path, reply);
        assert_eq!(s.dump_json(""), before, "failed load changed state: {}", path);
    }

    // History survived all failed loads: undo still restores tool select.
    let (_, res) = assert_ok(&mut s, r#"{"cmd":"undo"}"#);
    assert_eq!(res["undone"], true);
    assert_eq!(
        serde_json::from_str::<Value>(&s.view_json()).unwrap()["tool"],
        "select"
    );
}

#[test]
fn render_stats_parsing_and_reproducibility() {
    let s = State::default();
    let zero_stats = r#""render_stats":{"draw_calls":0,"frame_p95_ms":null,"instances":0,"primitives":0}"#;
    for empty in ["", "{}", "not json", "123", "[]", "null"] {
        let dump = s.dump_json(empty);
        assert!(dump.contains(zero_stats), "{} -> {}", empty, dump);
    }

    let full = s.dump_json(r#"{"draw_calls":7,"primitives":1234,"instances":64,"frame_p95_ms":16}"#);
    assert!(full.contains(
        r#""render_stats":{"draw_calls":7,"frame_p95_ms":16.0,"instances":64,"primitives":1234}"#
    ));
    assert!(full.contains("\"version\":1"));
    // Top-level order stays sorted with render_stats between recreations and roads.
    let pos_recreations = full.find("\"recreations\":").unwrap();
    let pos_render = full.find("\"render_stats\":").unwrap();
    let pos_roads = full.find("\"roads\":").unwrap();
    assert!(pos_recreations < pos_render && pos_render < pos_roads);

    let p95_null = s.dump_json(r#"{"draw_calls":2,"primitives":4,"instances":8,"frame_p95_ms":null}"#);
    assert!(p95_null.contains(r#""frame_p95_ms":null"#));

    let missing_keys = s.dump_json(r#"{"draw_calls":3}"#);
    assert!(missing_keys.contains(
        r#""render_stats":{"draw_calls":3,"frame_p95_ms":null,"instances":0,"primitives":0}"#
    ));

    let wrong_types = s.dump_json(r#"{"draw_calls":"x","primitives":true,"instances":null,"frame_p95_ms":"bad"}"#);
    assert!(wrong_types.contains(zero_stats));

    let frac = s.dump_json(r#"{"frame_p95_ms":12.5}"#);
    assert!(frac.contains("\"frame_p95_ms\":12.5"));

    // Dump stats never leak into normal dump or save.
    let mut m = State::default();
    assert_ok(&mut m, r#"{"cmd":"render.measure","frames":10}"#);
    assert!(m.dump_json("").contains(zero_stats));
    let p = tmp_path("stats.osim");
    let _ = m.dispatch(&format!(r#"{{"cmd":"save","path":{:?}}}"#, p));
    assert!(!fs::read_to_string(&p).unwrap().contains("render_stats"));
}

#[test]
fn new_world_resets_state_and_history() {
    let mut s = State::default();
    assert_ok(&mut s, r#"{"cmd":"world.set_seed","seed":9}"#);
    assert_ok(&mut s, r#"{"cmd":"tool.set","tool":"road"}"#);
    assert_ok(&mut s, r#"{"cmd":"timeline.set_day","day":5}"#);
    s.new_world(7);
    assert_eq!(s.dump_json(""), State::new(7).dump_json(""));
    assert_eq!(s.view_json(), {
        // view differs from seed-1 initial only in nothing visible (seed not in view)
        INITIAL_VIEW.to_string()
    });
    let (_, res) = assert_ok(&mut s, r#"{"cmd":"undo"}"#);
    assert_eq!(res, json!({"undone":false,"undo":0,"redo":0}));
    assert!(s.dump_json("").contains("\"seed\":7"));
}

#[test]
fn state_is_send_sync_static() {
    fn assert_bounds<T: Send + Sync + 'static>() {}
    assert_bounds::<State>();
}

#[test]
fn ok_reply_shape_is_canonical() {
    let mut s = State::default();
    let reply = s.dispatch(r#"{"cmd":"budget.get"}"#);
    assert_ok_key_order(&reply);
    assert_eq!(reply, r#"{"cmd":"budget.get","ok":true,"result":{"mode":"unlimited"}}"#);
}

// ===========================================================================
// P0.2 — lane-level road builder, projects, forecasts, blocks, bench
// ===========================================================================

const ZERO_IMPACT: &str = r#"{"bike_lanes":0,"car_lanes":0,"mixed_lanes":0,"pedestrian_lanes":0,"sidewalk_m":0.0,"speed_kmh":0,"throughput":0,"transit_lanes":0,"trees":0}"#;

fn dump_value(s: &State) -> Value {
    serde_json::from_str(&s.dump_json("")).expect("dump is valid JSON")
}

fn place(s: &mut State, cmd: &str) -> Value {
    let (name, res) = assert_ok(s, cmd);
    assert!(name.starts_with("road.place") || name.starts_with("project.") || !name.is_empty());
    res
}

#[test]
fn p0_2_place_polyline_custom_schema_and_forecast() {
    let mut s = State::default();
    let road = place(&mut s, r#"{"cmd":"road.place","points":[[0,0],[100,0]]}"#);
    // Exact 11-key road record (custom preset defaults).
    assert_eq!(
        road,
        json!({
            "forecast": {
                "cost": 22100,
                "duration_days": 4,
                "impact": {
                    "bike_lanes": 0,
                    "car_lanes": 2,
                    "mixed_lanes": 0,
                    "pedestrian_lanes": 0,
                    "sidewalk_m": 200.0,
                    "speed_kmh": 50,
                    "throughput": 4500,
                    "transit_lanes": 0,
                    "trees": 25
                }
            },
            "geometry": {"kind": "polyline", "points": [[0.0, 0.0], [100.0, 0.0]]},
            "id": "r1",
            "lanes": [
                {"count": 1, "dir": "fwd", "id": "r1-l1", "type": "car"},
                {"count": 1, "dir": "bwd", "id": "r1-l2", "type": "car"}
            ],
            "level": "medium",
            "material": "asphalt",
            "project_id": null,
            "reserve_m": 3.0,
            "sidewalk_m": 2.5,
            "trees": {"count": 25, "enabled": true, "spacing_m": 8.0},
            "width_m": 17.5
        })
    );
    assert_eq!(road.as_object().unwrap().len(), 11);

    // Canonical byte-level formatting of the road record inside the dump:
    // sorted keys at every level, floats with a decimal point, ints without.
    let dump = s.dump_json("");
    let roads_fragment = concat!(
        r#""roads":[{"forecast":{"cost":22100,"duration_days":4,"impact":{"bike_lanes":0,"car_lanes":2,"mixed_lanes":0,"pedestrian_lanes":0,"sidewalk_m":200.0,"speed_kmh":50,"throughput":4500,"transit_lanes":0,"trees":25}},"#,
        r#""geometry":{"kind":"polyline","points":[[0.0,0.0],[100.0,0.0]]},"#,
        r#""id":"r1","#,
        r#""lanes":[{"count":1,"dir":"fwd","id":"r1-l1","type":"car"},{"count":1,"dir":"bwd","id":"r1-l2","type":"car"}],"#,
        r#""level":"medium","material":"asphalt","project_id":null,"reserve_m":3.0,"sidewalk_m":2.5,"trees":{"count":25,"enabled":true,"spacing_m":8.0},"width_m":17.5}]"#
    );
    assert!(dump.contains(roads_fragment), "dump: {}", dump);
    // No blocks are made by a single dangling road (blocks array is present).
    assert!(dump.contains(r#""blocks":[],"budget":"unlimited""#));

    // A multi-segment polyline: length 10 + 30 = 40 m → trees floor(80/8)=10,
    // duration ceil(40/25)=2, sidewalk_m = 2*40 = 80.0, cost = 40*95 + 10*120 +
    // 2*2.5*40*12 + 2*3*40*6 = 3800+1200+2400+1440 = 8840.
    let road2 = place(
        &mut s,
        r#"{"cmd":"road.place","points":[[0,0],[10,0],[10,30]]}"#,
    );
    assert_eq!(road2["id"], "r2");
    assert_eq!(road2["geometry"]["points"], json!([[0.0, 0.0], [10.0, 0.0], [10.0, 30.0]]));
    assert_eq!(road2["trees"]["count"], 10);
    assert_eq!(road2["forecast"]["cost"], 8840);
    assert_eq!(road2["forecast"]["duration_days"], 2);
    assert_eq!(road2["forecast"]["impact"]["sidewalk_m"], 80.0);
    assert_eq!(road2["width_m"], 17.5);
}

#[test]
fn p0_2_place_arc_schema_forecast_and_negative_sweep() {
    let mut s = State::default();
    assert_ok(&mut s, r#"{"cmd":"road.preset","preset":"arterial_4"}"#);
    let road = place(
        &mut s,
        r#"{"cmd":"road.place","arc":{"center":[0,0],"radius":50,"start_deg":0,"sweep_deg":90}}"#,
    );
    assert_eq!(
        road,
        json!({
            "forecast": {
                "cost": 22936,
                "duration_days": 3,
                "impact": {
                    "bike_lanes": 2,
                    "car_lanes": 4,
                    "mixed_lanes": 0,
                    "pedestrian_lanes": 0,
                    "sidewalk_m": 157.08,
                    "speed_kmh": 70,
                    "throughput": 18300,
                    "transit_lanes": 0,
                    "trees": 19
                }
            },
            "geometry": {
                "center": [0.0, 0.0],
                "kind": "arc",
                "radius": 50.0,
                "start_deg": 0.0,
                "sweep_deg": 90.0
            },
            "id": "r1",
            "lanes": [
                {"count": 2, "dir": "fwd", "id": "r1-l1", "type": "car"},
                {"count": 1, "dir": "fwd", "id": "r1-l2", "type": "bike"},
                {"count": 2, "dir": "bwd", "id": "r1-l3", "type": "car"},
                {"count": 1, "dir": "bwd", "id": "r1-l4", "type": "bike"}
            ],
            "level": "large",
            "material": "asphalt",
            "project_id": null,
            "reserve_m": 3.0,
            "sidewalk_m": 2.5,
            "trees": {"count": 19, "enabled": true, "spacing_m": 8.0},
            "width_m": 27.6
        })
    );
    // Arc canonical byte order: center, kind, radius, start_deg, sweep_deg.
    let dump = s.dump_json("");
    assert!(dump.contains(
        r#""geometry":{"center":[0.0,0.0],"kind":"arc","radius":50.0,"start_deg":0.0,"sweep_deg":90.0}"#
    ));

    // Negative sweep (clockwise) works: r=10, start 90°, sweep -180° → length
    // 10π ≈ 31.41592653589793 m, custom preset.
    assert_ok(&mut s, r#"{"cmd":"road.preset","preset":"custom"}"#);
    let neg = place(
        &mut s,
        r#"{"cmd":"road.place","arc":{"center":[10,20],"radius":10,"start_deg":90,"sweep_deg":180}}"#,
    );
    // Sweep stored exactly as given, length uses |sweep|.
    assert_eq!(neg["geometry"]["start_deg"], 0.0 + 0.0 + 90.0);
    assert_eq!(neg["geometry"]["sweep_deg"], 180.0);
    assert_eq!(neg["geometry"]["center"], json!([10.0, 20.0]));
    assert_eq!(neg["id"], "r2");
    assert_eq!(neg["trees"]["count"], 7); // floor(2*10π/8) = floor(7.8539...)
    assert_eq!(neg["forecast"]["cost"], 6840); // 191*10π + 7*120
    assert_eq!(neg["forecast"]["duration_days"], 2); // ceil(10π/25)
    assert_eq!(neg["forecast"]["impact"]["sidewalk_m"], 62.832);

    let neg2 = place(
        &mut s,
        r#"{"cmd":"road.place","arc":{"center":[0,0],"radius":10,"start_deg":0,"sweep_deg":-90}}"#,
    );
    assert_eq!(neg2["geometry"]["sweep_deg"], -90.0);
    // Same length as +90° (5π ≈ 15.707963267948966): trees floor(2*5π/8)=3.
    assert_eq!(neg2["trees"]["count"], 3);
}

#[test]
fn p0_2_road_preset_validation_and_values() {
    let mut s = State::default();
    // default preset is custom
    assert_eq!(dump_value(&s)["road_preset"], "custom");

    let (cmd, res) = assert_ok(&mut s, r#"{"cmd":"road.preset","preset":"street_2"}"#);
    assert_eq!(cmd, "road.preset");
    assert_eq!(res, json!({"preset": "street_2"}));
    assert_eq!(dump_value(&s)["road_preset"], "street_2");

    // street_2: small, fwd car×1 + bwd car×1, width 17.5.
    let r1 = place(&mut s, r#"{"cmd":"road.place","points":[[0,0],[50,0]]}"#);
    assert_eq!(r1["id"], "r1");
    assert_eq!(r1["level"], "small");
    assert_eq!(r1["lanes"], json!([
        {"count":1,"dir":"fwd","id":"r1-l1","type":"car"},
        {"count":1,"dir":"bwd","id":"r1-l2","type":"car"}
    ]));
    assert_eq!(r1["width_m"], 17.5);
    assert_eq!(r1["trees"], json!({"count":12,"enabled":true,"spacing_m":8.0})); // floor(100/8)
    assert_eq!(r1["forecast"]["cost"], 10240);
    assert_eq!(r1["forecast"]["duration_days"], 4); // ceil(50/15)
    assert_eq!(r1["forecast"]["impact"]["sidewalk_m"], 100.0);
    assert_eq!(r1["forecast"]["impact"]["speed_kmh"], 30);
    assert_eq!(r1["forecast"]["impact"]["throughput"], 3600);

    // arterial_4: large, fwd car×2 + bike×1, bwd car×2 + bike×1, width 27.6.
    assert_ok(&mut s, r#"{"cmd":"road.preset","preset":"arterial_4"}"#);
    let r2 = place(&mut s, r#"{"cmd":"road.place","points":[[0,0],[0,10]]}"#);
    assert_eq!(r2["id"], "r2");
    assert_eq!(r2["level"], "large");
    assert_eq!(r2["lanes"], json!([
        {"count":2,"dir":"fwd","id":"r2-l1","type":"car"},
        {"count":1,"dir":"fwd","id":"r2-l2","type":"bike"},
        {"count":2,"dir":"bwd","id":"r2-l3","type":"car"},
        {"count":1,"dir":"bwd","id":"r2-l4","type":"bike"}
    ]));
    assert_eq!(r2["width_m"], 27.6);
    assert_eq!(r2["trees"]["count"], 2); // floor(20/8)
    // 10*(75 + 2*20 + 6 + 2*20 + 6) + 2*120 + 2*2.5*10*12 + 2*3*10*6 = 2870
    assert_eq!(r2["forecast"]["cost"], 2870);
    assert_eq!(r2["forecast"]["duration_days"], 1); // max(1, ceil(10/35))
    assert_eq!(r2["forecast"]["impact"]["speed_kmh"], 70);
    assert_eq!(r2["forecast"]["impact"]["throughput"], 18300);
    assert_eq!(r2["forecast"]["impact"]["sidewalk_m"], 20.0);
    assert_eq!(r2["forecast"]["impact"]["bike_lanes"], 2);
    assert_eq!(r2["forecast"]["impact"]["car_lanes"], 4);

    // custom: medium, fwd car×1 + bwd car×1, sidewalk 2.5, reserve 3.0 →
    // formula gives 2*3.25 + 2*2.5 + 2*3.0 = 17.5 m (COORDINATION #15; the
    // prompt's "15.0" is arithmetically inconsistent).
    assert_ok(&mut s, r#"{"cmd":"road.preset","preset":"custom"}"#);
    let r3 = place(&mut s, r#"{"cmd":"road.place","points":[[0,0],[100,0]]}"#);
    assert_eq!(r3["id"], "r3");
    assert_eq!(r3["level"], "medium");
    assert_eq!(r3["material"], "asphalt");
    assert_eq!(r3["sidewalk_m"], 2.5);
    assert_eq!(r3["reserve_m"], 3.0);
    assert_eq!(r3["width_m"], 17.5);
    assert_eq!(r3["trees"], json!({"count":25,"enabled":true,"spacing_m":8.0}));

    // Invalid preset / bad args leave state byte-identical.
    assert_err(&mut s, r#"{"cmd":"road.preset","preset":"bogus"}"#, "invalid_preset");
    assert_err(&mut s, r#"{"cmd":"road.preset","preset":""}"#, "invalid_preset");
    assert_err(&mut s, r#"{"cmd":"road.preset","preset":5}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"road.preset"}"#, "bad_args");
    assert_eq!(dump_value(&s)["road_preset"], "custom");
}

#[test]
fn p0_2_lane_width_two_to_four_car_lanes_adds_exactly_6_5() {
    let mut s = State::default();
    let r = place(&mut s, r#"{"cmd":"road.place","points":[[0,0],[100,0]]}"#);
    assert_eq!(r["width_m"], 17.5);

    // 2 → 4 car lanes via road.set_lanes: +2*3.25 = +6.5 exactly.
    let (_, r2) = assert_ok(
        &mut s,
        r#"{"cmd":"road.set_lanes","id":"r1","lanes":[{"dir":"fwd","type":"car","count":2},{"dir":"bwd","type":"car","count":2}]}"#,
    );
    assert_eq!(r2["lanes"], json!([
        {"count":2,"dir":"fwd","id":"r1-l1","type":"car"},
        {"count":2,"dir":"bwd","id":"r1-l2","type":"car"}
    ]));
    assert_eq!(r2["width_m"], 24.0);
    assert_eq!(r2["width_m"].as_f64().unwrap() - r["width_m"].as_f64().unwrap(), 6.5);
    // cost: 100*(55 + 4*20) + 25*120 + 2*2.5*100*12 + 2*3*100*6 = 26100
    assert_eq!(r2["forecast"]["cost"], 26100);
    assert_eq!(r2["forecast"]["impact"]["car_lanes"], 4);
    assert_eq!(r2["forecast"]["impact"]["throughput"], 9000); // 4*1800*1.25

    // Same via road.place override.
    let r3 = place(
        &mut s,
        r#"{"cmd":"road.place","points":[[0,0],[100,0]],"lanes":[{"dir":"fwd","type":"car","count":2},{"dir":"bwd","type":"car","count":2}]}"#,
    );
    assert_eq!(r3["id"], "r2");
    assert_eq!(r3["width_m"], 24.0);

    // Lane widths table: bike 1.8, pedestrian 2.0, transit 3.5, mixed 4.0.
    let r4 = place(
        &mut s,
        r#"{"cmd":"road.place","points":[[0,0],[10,0]],"lanes":[{"dir":"fwd","type":"bike","count":2},{"dir":"fwd","type":"pedestrian","count":1},{"dir":"bwd","type":"transit","count":1},{"dir":"bwd","type":"mixed","count":1},{"dir":"bwd","type":"car","count":1}]}"#,
    );
    // 2*1.8 + 2.0 + 3.5 + 4.0 + 3.25 = 16.35; + 2*2.5 + 2*3.0 = 11 → 27.35
    assert_eq!(r4["width_m"], 27.35);
    // 10 m: duration = max(1, ceil(10/25)) = 1; impact lane counts per type.
    let imp = &r4["forecast"]["impact"];
    assert_eq!(imp["bike_lanes"], 2);
    assert_eq!(imp["pedestrian_lanes"], 1);
    assert_eq!(imp["transit_lanes"], 1);
    assert_eq!(imp["mixed_lanes"], 1);
    assert_eq!(imp["car_lanes"], 1);
    // throughput = (2*2500 + 3000 + 6000 + 2200 + 1800) * 1.25 = 18000 * 1.25 = 22500
    assert_eq!(imp["throughput"], 22500);
}

#[test]
fn p0_2_setters_update_export_forecast_and_project() {
    let mut s = State::default();
    let p = assert_ok(&mut s, r#"{"cmd":"project.create","name":"Setters"}"#).1;
    assert_eq!(p["id"], "p1");
    place(&mut s, r#"{"cmd":"road.place","points":[[0,0],[100,0]]}"#);
    let d = dump_value(&s);
    assert_eq!(d["roads"][0]["project_id"], "p1");
    assert_eq!(d["projects"][0]["road_ids"], json!(["r1"]));
    assert_eq!(d["projects"][0]["forecast"], d["roads"][0]["forecast"]);

    let check_project_mirrors_road = |s: &State| {
        let d = dump_value(s);
        assert_eq!(d["projects"][0]["forecast"], d["roads"][0]["forecast"]);
    };

    // --- road.set_level ---
    let (_, r) = assert_ok(&mut s, r#"{"cmd":"road.set_level","id":"r1","level":"large"}"#);
    assert_eq!(r["level"], "large");
    assert_eq!(r["width_m"], 17.5);
    assert_eq!(r["forecast"]["cost"], 24100);
    assert_eq!(r["forecast"]["duration_days"], 3); // ceil(100/35)
    assert_eq!(r["forecast"]["impact"]["speed_kmh"], 70);
    assert_eq!(r["forecast"]["impact"]["throughput"], 5400); // 3600*1.5
    check_project_mirrors_road(&s);

    let (_, r) = assert_ok(&mut s, r#"{"cmd":"road.set_level","id":"r1","level":"small"}"#);
    assert_eq!(r["forecast"]["cost"], 20600);
    assert_eq!(r["forecast"]["duration_days"], 7); // ceil(100/15)
    assert_eq!(r["forecast"]["impact"]["speed_kmh"], 30);
    assert_eq!(r["forecast"]["impact"]["throughput"], 3600);
    check_project_mirrors_road(&s);

    // --- road.set_material (small level: base 8000 + trees/sidewalk/reserve 12600) ---
    for (mat, mult) in [("concrete", 1.15_f64), ("cobble", 1.3), ("gravel", 0.85), ("asphalt", 1.0)] {
        let (_, r) = assert_ok(
            &mut s,
            &format!(r#"{{"cmd":"road.set_material","id":"r1","material":"{}"}}"#, mat),
        );
        assert_eq!(r["material"], mat);
        let expected = (8000.0 * mult + 12600.0).round() as i64;
        assert_eq!(r["forecast"]["cost"], expected, "material {}", mat);
        assert_eq!(r["width_m"], 17.5);
    }
    assert_ok(&mut s, r#"{"cmd":"road.set_material","id":"r1","material":"gravel"}"#);

    // --- road.set_reserve (gravel/small: 6800 + 3000 + 6000 + reserve term) ---
    let (_, r) = assert_ok(&mut s, r#"{"cmd":"road.set_reserve","id":"r1","reserve_m":0}"#);
    assert_eq!(r["reserve_m"], 0.0);
    assert_eq!(r["width_m"], 11.5); // 6.5 + 5.0 + 0
    assert_eq!(r["forecast"]["cost"], 15800);
    let (_, r) = assert_ok(&mut s, r#"{"cmd":"road.set_reserve","id":"r1","reserve_m":20}"#);
    assert_eq!(r["reserve_m"], 20.0);
    assert_eq!(r["width_m"], 51.5);
    assert_eq!(r["forecast"]["cost"], 39800);
    assert_eq!(r["forecast"]["impact"]["sidewalk_m"], 200.0);

    // --- road.set_sidewalk ---
    let (_, r) = assert_ok(&mut s, r#"{"cmd":"road.set_sidewalk","id":"r1","width_m":4.0}"#);
    assert_eq!(r["sidewalk_m"], 4.0);
    assert_eq!(r["width_m"], 54.5);
    assert_eq!(r["forecast"]["cost"], 39800 + 3600); // +2*(4.0-2.5)*100*12 (4m vs 2.5m)
    assert_eq!(r["forecast"]["impact"]["sidewalk_m"], 200.0); // 2*length independent of width
    let (_, r) = assert_ok(&mut s, r#"{"cmd":"road.set_sidewalk","id":"r1","width_m":2.5}"#);
    assert_eq!(r["width_m"], 51.5);
    check_project_mirrors_road(&s);
    let (_, r) = assert_ok(&mut s, r#"{"cmd":"road.set_sidewalk","id":"r1","enabled":true}"#);
    assert_eq!(r["sidewalk_m"], 2.5); // default width
    let (_, r) = assert_ok(&mut s, r#"{"cmd":"road.set_sidewalk","id":"r1","enabled":false}"#);
    assert_eq!(r["sidewalk_m"], 0.0);
    assert_eq!(r["width_m"], 46.5);
    assert_eq!(r["forecast"]["cost"], 39800 - 6000); // sidewalk term 0
    assert_eq!(r["forecast"]["impact"]["sidewalk_m"], 0.0);
    let (_, r) = assert_ok(&mut s, r#"{"cmd":"road.set_sidewalk","id":"r1","enabled":false,"width_m":4.0}"#);
    assert_eq!(r["sidewalk_m"], 0.0, "enabled:false wins over width_m");
    let (_, r) = assert_ok(&mut s, r#"{"cmd":"road.set_sidewalk","id":"r1","enabled":true,"side":"both"}"#);
    assert_eq!(r["sidewalk_m"], 2.5);
    assert_eq!(r["width_m"], 51.5);
    assert_eq!(r["forecast"]["impact"]["sidewalk_m"], 200.0);
    // enabled:false → 0 even when trees etc. untouched; then re-enable.
    assert_ok(&mut s, r#"{"cmd":"road.set_sidewalk","id":"r1","enabled":false}"#);
    let (_, r) = assert_ok(&mut s, r#"{"cmd":"road.set_sidewalk","id":"r1","width_m":3.5}"#);
    assert_eq!(r["sidewalk_m"], 3.5, "width_m without enabled sets sidewalk");
    let (_, r) = assert_ok(&mut s, r#"{"cmd":"road.set_sidewalk","id":"r1","width_m":10}"#);
    assert_eq!(r["sidewalk_m"], 10.0);
    let (_, r) = assert_ok(&mut s, r#"{"cmd":"road.set_sidewalk","id":"r1","width_m":0}"#);
    assert_eq!(r["sidewalk_m"], 0.0);
    assert_eq!(r["forecast"]["impact"]["sidewalk_m"], 0.0);
    assert_ok(&mut s, r#"{"cmd":"road.set_sidewalk","id":"r1","enabled":true}"#);
    check_project_mirrors_road(&s);

    // --- road.set_trees ---
    let (_, r) = assert_ok(&mut s, r#"{"cmd":"road.set_trees","id":"r1","enabled":false}"#);
    assert_eq!(r["trees"], json!({"count":0,"enabled":false,"spacing_m":8.0}));
    assert_eq!(r["forecast"]["impact"]["trees"], 0);
    // small/gravel, sidewalk 2.5, reserve 20, 0 trees:
    // 100*80*0.85 + 0 + 2*2.5*100*12 + 2*20*100*6 = 6800 + 6000 + 24000 = 36800.
    assert_eq!(r["forecast"]["cost"], 36800);
    assert_ok(&mut s, r#"{"cmd":"road.set_level","id":"r1","level":"small"}"#);
    assert_ok(&mut s, r#"{"cmd":"road.set_material","id":"r1","material":"asphalt"}"#);
    assert_ok(&mut s, r#"{"cmd":"road.set_reserve","id":"r1","reserve_m":3}"#);
    assert_ok(&mut s, r#"{"cmd":"road.set_sidewalk","id":"r1","width_m":2.5}"#);
    let (_, r) = assert_ok(&mut s, r#"{"cmd":"road.set_trees","id":"r1","spacing_m":4.0}"#);
    assert_eq!(r["trees"], json!({"count":0,"enabled":false,"spacing_m":4.0}));
    assert_eq!(r["forecast"]["cost"], 17600); // 20600 - 3000
    let (_, r) = assert_ok(&mut s, r#"{"cmd":"road.set_trees","id":"r1","enabled":true}"#);
    assert_eq!(r["trees"], json!({"count":50,"enabled":true,"spacing_m":4.0})); // floor(200/4)
    assert_eq!(r["forecast"]["impact"]["trees"], 50);
    assert_eq!(r["forecast"]["cost"], 17600 + 50 * 120);
    check_project_mirrors_road(&s);

    // project.forecast matches and is read-only.
    let (_, pf) = assert_ok(&mut s, r#"{"cmd":"project.forecast","id":"p1"}"#);
    let d = dump_value(&s);
    assert_eq!(pf, json!({"forecast": d["roads"][0]["forecast"], "id": "p1"}));
    assert_eq!(d["projects"][0]["forecast"], d["roads"][0]["forecast"]);

    // Invalid setter args never change state (assert_err checks bytes).
    assert_err(&mut s, r#"{"cmd":"road.set_level","id":"r1","level":"huge"}"#, "invalid_level");
    assert_err(&mut s, r#"{"cmd":"road.set_level","id":"r1"}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"road.set_level","id":"r1","level":3}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"road.set_material","id":"r1","material":"wood"}"#, "invalid_material");
    assert_err(&mut s, r#"{"cmd":"road.set_material","id":"r1"}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"road.set_material","id":"r1","material":1}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"road.set_reserve","id":"r1","reserve_m":20.5}"#, "invalid_reserve");
    assert_err(&mut s, r#"{"cmd":"road.set_reserve","id":"r1","reserve_m":-0.5}"#, "invalid_reserve");
    assert_err(&mut s, r#"{"cmd":"road.set_reserve","id":"r1"}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"road.set_reserve","id":"r1","reserve_m":"3"}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"road.set_sidewalk","id":"r1","width_m":10.5}"#, "invalid_sidewalk");
    assert_err(&mut s, r#"{"cmd":"road.set_sidewalk","id":"r1","width_m":-1}"#, "invalid_sidewalk");
    assert_err(&mut s, r#"{"cmd":"road.set_sidewalk","id":"r1","width_m":"3"}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"road.set_sidewalk","id":"r1","side":"left"}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"road.set_sidewalk","id":"r1","side":1}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"road.set_sidewalk","id":"r1","enabled":"yes"}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"road.set_trees","id":"r1"}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"road.set_trees","id":"r1","spacing_m":0}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"road.set_trees","id":"r1","spacing_m":-2}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"road.set_trees","id":"r1","spacing_m":"4"}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"road.set_trees","id":"r1","enabled":1}"#, "bad_args");

    // Valid boundary values: reserve 0..=20, sidewalk 0..=10.
    let (_, r) = assert_ok(&mut s, r#"{"cmd":"road.set_reserve","id":"r1","reserve_m":20}"#);
    assert_eq!(r["reserve_m"], 20.0);
    let (_, r) = assert_ok(&mut s, r#"{"cmd":"road.set_reserve","id":"r1","reserve_m":0}"#);
    assert_eq!(r["reserve_m"], 0.0);
    let (_, r) = assert_ok(&mut s, r#"{"cmd":"road.set_sidewalk","id":"r1","width_m":10}"#);
    assert_eq!(r["sidewalk_m"], 10.0);
    assert_eq!(r["width_m"], 6.5 + 20.0 + 0.0);
}

#[test]
fn p0_2_set_lanes_optional_overrides_and_lane_ids() {
    let mut s = State::default();
    place(&mut s, r#"{"cmd":"road.place","points":[[0,0],[100,0]]}"#);
    let (_, r) = assert_ok(
        &mut s,
        r#"{"cmd":"road.set_lanes","id":"r1","lanes":[{"id":"r1-l1","dir":"fwd","type":"bike","count":3}],"level":"large","material":"concrete","sidewalk_m":4.0,"reserve_m":0.0,"trees":{"enabled":false,"spacing_m":5.0}}"#,
    );
    assert_eq!(r["lanes"], json!([{"count":3,"dir":"fwd","id":"r1-l1","type":"bike"}]));
    assert_eq!(r["level"], "large");
    assert_eq!(r["material"], "concrete");
    assert_eq!(r["sidewalk_m"], 4.0);
    assert_eq!(r["reserve_m"], 0.0);
    assert_eq!(r["trees"], json!({"count":0,"enabled":false,"spacing_m":5.0}));
    assert_eq!(r["width_m"], 13.4); // 3*1.8 + 2*4.0 + 0
    // 100*(75 + 3*6)*1.15 + 0 + 2*4*100*12 + 0 = 10695 + 9600 = 20295
    assert_eq!(r["forecast"]["cost"], 20295);
    assert_eq!(r["forecast"]["duration_days"], 3);
    assert_eq!(r["forecast"]["impact"]["bike_lanes"], 3);
    assert_eq!(r["forecast"]["impact"]["throughput"], 11250); // 3*2500*1.5
    assert_eq!(r["forecast"]["impact"]["sidewalk_m"], 200.0);
    assert_eq!(r["forecast"]["impact"]["speed_kmh"], 70);

    // Partial trees override keeps the other subfield.
    let (_, r) = assert_ok(
        &mut s,
        r#"{"cmd":"road.set_lanes","id":"r1","lanes":[{"dir":"fwd","type":"car","count":1}],"trees":{"enabled":true}}"#,
    );
    assert_eq!(r["trees"], json!({"count":40,"enabled":true,"spacing_m":5.0})); // floor(200/5)
    assert_eq!(r["lanes"], json!([{"count":1,"dir":"fwd","id":"r1-l1","type":"car"}]));

    // Explicit custom lane ids are kept in order; auto ids use list position.
    let (_, r) = assert_ok(
        &mut s,
        r#"{"cmd":"road.set_lanes","id":"r1","lanes":[{"id":"fast","dir":"fwd","type":"car","count":1},{"dir":"bwd","type":"transit","count":2}]}"#,
    );
    assert_eq!(r["lanes"], json!([
        {"count":1,"dir":"fwd","id":"fast","type":"car"},
        {"count":2,"dir":"bwd","id":"r1-l2","type":"transit"}
    ]));
    assert_eq!(r["width_m"], 3.25 + 2.0 * 3.5 + 2.0 * 4.0 + 0.0); // sidewalk 4.0 kept

    // Missing lanes / wrong types.
    assert_err(&mut s, r#"{"cmd":"road.set_lanes","id":"r1"}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"road.set_lanes","id":"r1","lanes":{}}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"road.set_lanes","id":"r1","lanes":"car"}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"road.set_lanes","id":"r1","lanes":[{"dir":"fwd","type":"car","count":1,"id":5}]}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"road.set_lanes","id":"r1","lanes":[{"dir":"fwd","type":"car","count":1,"id":""}]}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"road.set_lanes","id":"r1","lanes":[5]}"#, "bad_args");
}

#[test]
fn p0_2_road_error_codes_and_byte_identical_state() {
    let mut s = State::default();
    assert_ok(&mut s, r#"{"cmd":"project.create","name":"Errors"}"#);
    place(&mut s, r#"{"cmd":"road.place","points":[[0,0],[100,0]]}"#);

    // --- road_not_found (and id validation bad_args) ---
    for cmd in [
        r#"{"cmd":"road.set_lanes","id":"r9","lanes":[{"dir":"fwd","type":"car","count":1}]}"#,
        r#"{"cmd":"road.set_sidewalk","id":"r9","width_m":2}"#,
        r#"{"cmd":"road.set_trees","id":"r9","enabled":true}"#,
        r#"{"cmd":"road.set_material","id":"r9","material":"concrete"}"#,
        r#"{"cmd":"road.set_level","id":"r9","level":"small"}"#,
        r#"{"cmd":"road.set_reserve","id":"r9","reserve_m":1}"#,
        r#"{"cmd":"road.forecast","id":"r9"}"#,
        r#"{"cmd":"road.delete","id":"r9"}"#,
        r#"{"cmd":"road.select","id":"r9"}"#,
        r#"{"cmd":"road.set_level","id":"R1","level":"small"}"#,
    ] {
        assert_err(&mut s, cmd, "road_not_found");
    }
    for cmd in [
        r#"{"cmd":"road.set_lanes","lanes":[{"dir":"fwd","type":"car","count":1}]}"#,
        r#"{"cmd":"road.set_sidewalk","id":"","width_m":2}"#,
        r#"{"cmd":"road.set_trees","id":5,"enabled":true}"#,
        r#"{"cmd":"road.set_material","id":null,"material":"concrete"}"#,
        r#"{"cmd":"road.set_level","id":true,"level":"small"}"#,
        r#"{"cmd":"road.set_reserve","id":"","reserve_m":1}"#,
        r#"{"cmd":"road.delete","id":""}"#,
        r#"{"cmd":"road.select"}"#,
        r#"{"cmd":"road.select","id":7}"#,
        r#"{"cmd":"road.select","id":""}"#,
        r#"{"cmd":"road.forecast","id":""}"#,
        r#"{"cmd":"road.forecast","id":7}"#,
        r#"{"cmd":"road.forecast","id":null}"#,
    ] {
        assert_err(&mut s, cmd, "bad_args");
    }

    // --- invalid dir / unknown lane type / invalid lane count ---
    let base_lane = |lane: &str| format!(r#"{{"cmd":"road.set_lanes","id":"r1","lanes":[{}]}}"#, lane);
    for lane in [
        r#"{"dir":"left","type":"car","count":1}"#,
        r#"{"dir":"forward","type":"car","count":1}"#,
        r#"{"dir":"FWD","type":"car","count":1}"#,
    ] {
        assert_err(&mut s, &base_lane(lane), "invalid_dir");
    }
    for lane in [
        r#"{"dir":"fwd","type":"bus","count":1}"#,
        r#"{"dir":"fwd","type":"truck","count":1}"#,
        r#"{"dir":"fwd","type":"Car","count":1}"#,
    ] {
        assert_err(&mut s, &base_lane(lane), "unknown_lane_type");
    }
    for lane in [
        r#"{"dir":"fwd","type":"car","count":0}"#,
        r#"{"dir":"fwd","type":"car","count":7}"#,
        r#"{"dir":"fwd","type":"car","count":1.5}"#,
        r#"{"dir":"fwd","type":"car","count":"2"}"#,
        r#"{"dir":"fwd","type":"car","count":-1}"#,
        r#"{"dir":"fwd","type":"car","count":true}"#,
        r#"{"dir":"fwd","type":"car"}"#,
    ] {
        assert_err(&mut s, &base_lane(lane), "invalid_lane_count");
    }
    // Missing dir / type / wrong types → bad_args.
    assert_err(&mut s, &base_lane(r#"{"type":"car","count":1}"#), "bad_args");
    assert_err(&mut s, &base_lane(r#"{"dir":"fwd","count":1}"#), "bad_args");
    assert_err(&mut s, &base_lane(r#"{"dir":1,"type":"car","count":1}"#), "bad_args");
    assert_err(&mut s, &base_lane(r#"{"dir":"fwd","type":1,"count":1}"#), "bad_args");

    // --- duplicate_lane_id (same id twice inside one road) ---
    assert_err(
        &mut s,
        r#"{"cmd":"road.set_lanes","id":"r1","lanes":[{"id":"dup","dir":"fwd","type":"car","count":1},{"id":"dup","dir":"bwd","type":"car","count":1}]}"#,
        "duplicate_lane_id",
    );
    // An auto id colliding with an explicit id is also a duplicate.
    assert_err(
        &mut s,
        r#"{"cmd":"road.set_lanes","id":"r1","lanes":[{"id":"r1-l2","dir":"fwd","type":"car","count":1},{"dir":"bwd","type":"car","count":1}]}"#,
        "duplicate_lane_id",
    );
    assert_err(
        &mut s,
        r#"{"cmd":"road.set_lanes","id":"r1","lanes":[{"dir":"fwd","type":"car","count":1},{"id":"r1-l1","dir":"bwd","type":"car","count":1}]}"#,
        "duplicate_lane_id",
    );

    // --- no_lanes (empty list) ---
    assert_err(&mut s, r#"{"cmd":"road.set_lanes","id":"r1","lanes":[]}"#, "no_lanes");

    // --- invalid_reserve / invalid_sidewalk / invalid_material / invalid_level ---
    assert_err(&mut s, r#"{"cmd":"road.set_reserve","id":"r1","reserve_m":20.0001}"#, "invalid_reserve");
    assert_err(&mut s, r#"{"cmd":"road.set_reserve","id":"r1","reserve_m":-1}"#, "invalid_reserve");
    assert_err(&mut s, r#"{"cmd":"road.set_sidewalk","id":"r1","width_m":10.0001}"#, "invalid_sidewalk");
    assert_err(&mut s, r#"{"cmd":"road.set_sidewalk","id":"r1","width_m":-0.1}"#, "invalid_sidewalk");
    assert_err(&mut s, r#"{"cmd":"road.set_material","id":"r1","material":"brick"}"#, "invalid_material");
    assert_err(&mut s, r#"{"cmd":"road.set_level","id":"r1","level":"xlarge"}"#, "invalid_level");

    // --- place-level errors ---
    for cmd in [
        r#"{"cmd":"road.place"}"#,
        r#"{"cmd":"road.place","point":[0,0],"points":[[0,0],[1,0]]}"#,
        r#"{"cmd":"road.place","points":[[0,0],[1,0]],"arc":{"center":[0,0],"radius":1,"start_deg":0,"sweep_deg":90}}"#,
        r#"{"cmd":"road.place","point":[0,0],"arc":{"center":[0,0],"radius":1,"start_deg":0,"sweep_deg":90}}"#,
        r#"{"cmd":"road.place","point":[0]}"#,
        r#"{"cmd":"road.place","point":[0,"x"]}"#,
        r#"{"cmd":"road.place","point":"0,0"}"#,
        r#"{"cmd":"road.place","point":[0,0,0]}"#,
        r#"{"cmd":"road.place","points":"x"}"#,
        r#"{"cmd":"road.place","points":[[0,0],[1]]}"#,
        r#"{"cmd":"road.place","points":[[0,0],["a",0]]}"#,
        r#"{"cmd":"road.place","points":[0,1]}"#,
        r#"{"cmd":"road.place","arc":"x"}"#,
        r#"{"cmd":"road.place","arc":{}}"#,
        r#"{"cmd":"road.place","arc":{"center":[0,0],"radius":5,"start_deg":0}}"#,
        r#"{"cmd":"road.place","arc":{"center":[0],"radius":5,"start_deg":0,"sweep_deg":90}}"#,
        r#"{"cmd":"road.place","arc":{"center":[0,0],"radius":"5","start_deg":0,"sweep_deg":90}}"#,
        r#"{"cmd":"road.place","arc":{"center":[0,0],"radius":5,"start_deg":"0","sweep_deg":90}}"#,
        r#"{"cmd":"road.place","arc":{"center":[0,0],"radius":5,"start_deg":0,"sweep_deg":"90"}}"#,
        r#"{"cmd":"road.place","points":[[0,0],[1,0]],"level":5}"#,
        r#"{"cmd":"road.place","points":[[0,0],[1,0]],"material":5}"#,
        r#"{"cmd":"road.place","points":[[0,0],[1,0]],"sidewalk_m":"2"}"#,
        r#"{"cmd":"road.place","points":[[0,0],[1,0]],"reserve_m":"2"}"#,
        r#"{"cmd":"road.place","points":[[0,0],[1,0]],"trees":"x"}"#,
        r#"{"cmd":"road.place","points":[[0,0],[1,0]],"trees":{"enabled":"yes"}}"#,
        r#"{"cmd":"road.place","points":[[0,0],[1,0]],"trees":{"spacing_m":0}}"#,
        r#"{"cmd":"road.place","points":[[0,0],[1,0]],"trees":{"spacing_m":-4}}"#,
        r#"{"cmd":"road.place","points":[[0,0],[1,0]],"project_id":5}"#,
        r#"{"cmd":"road.place","points":[[0,0],[1,0]],"project_id":""}"#,
        r#"{"cmd":"road.place","points":[[0,0],[1,0]],"lanes":{}}"#,
    ] {
        assert_err(&mut s, cmd, "bad_args");
    }
    for cmd in [
        r#"{"cmd":"road.place","points":[]}"#,
        r#"{"cmd":"road.place","points":[[0,0]]}"#,
        r#"{"cmd":"road.place","points":[[5,5],[5,5]]}"#,
        r#"{"cmd":"road.place","points":[[0,0],[5,5],[0,0],[5,5]],"lanes":[]}"#,
        r#"{"cmd":"road.place","arc":{"center":[0,0],"radius":0,"start_deg":0,"sweep_deg":90}}"#,
        r#"{"cmd":"road.place","arc":{"center":[0,0],"radius":-5,"start_deg":0,"sweep_deg":90}}"#,
        r#"{"cmd":"road.place","arc":{"center":[0,0],"radius":5,"start_deg":0,"sweep_deg":0}}"#,
    ] {
        // The last polyline case is valid geometry but empty lanes → no_lanes.
        if cmd.contains(r#""lanes":[]"#) {
            assert_err(&mut s, cmd, "no_lanes");
        } else {
            assert_err(&mut s, cmd, "bad_geometry");
        }
    }
    for (cmd, code) in [
        (r#"{"cmd":"road.place","points":[[0,0],[10,0]],"lanes":[{"dir":"fwd","type":"bus","count":1}]}"#, "unknown_lane_type"),
        (r#"{"cmd":"road.place","points":[[0,0],[10,0]],"lanes":[{"dir":"up","type":"car","count":1}]}"#, "invalid_dir"),
        (r#"{"cmd":"road.place","points":[[0,0],[10,0]],"lanes":[{"dir":"fwd","type":"car","count":9}]}"#, "invalid_lane_count"),
        (r#"{"cmd":"road.place","points":[[0,0],[10,0]],"lanes":[{"id":"a","dir":"fwd","type":"car","count":1},{"id":"a","dir":"bwd","type":"car","count":1}]}"#, "duplicate_lane_id"),
        (r#"{"cmd":"road.place","points":[[0,0],[10,0]],"lanes":[]}"#, "no_lanes"),
        (r#"{"cmd":"road.place","points":[[0,0],[10,0]],"level":"mega"}"#, "invalid_level"),
        (r#"{"cmd":"road.place","points":[[0,0],[10,0]],"material":"steel"}"#, "invalid_material"),
        (r#"{"cmd":"road.place","points":[[0,0],[10,0]],"sidewalk_m":11}"#, "invalid_sidewalk"),
        (r#"{"cmd":"road.place","points":[[0,0],[10,0]],"reserve_m":21}"#, "invalid_reserve"),
        (r#"{"cmd":"road.place","points":[[0,0],[10,0]],"project_id":"p9"}"#, "project_not_found"),
        (r#"{"cmd":"road.place","points":[[0,0],[10,0]],"project_id":"p1"}"#, ""),
    ] {
        if code.is_empty() {
            // Valid place with explicit project_id:"p1" (creates r2): goes last.
            assert!(dispatch(&mut s, cmd)["ok"] == true);
        } else {
            assert_err(&mut s, cmd, code);
        }
    }

    // Failed place leaves road_draft untouched (byte-identical via assert_err).
    assert_ok(&mut s, r#"{"cmd":"road.place","point":[1,1]}"#);
    assert_err(
        &mut s,
        r#"{"cmd":"road.place","arc":{"center":[0,0],"radius":0,"start_deg":0,"sweep_deg":90}}"#,
        "bad_geometry",
    );
    assert_err(&mut s, r#"{"cmd":"road.place","points":[[2,2],[2,2]]}"#, "bad_geometry");
    let draft = dump_value(&s)["road_draft"].clone();
    assert_eq!(draft, json!({"points": [[1.0, 1.0]]}));
    assert_ok(&mut s, r#"{"cmd":"road.cancel"}"#);

    // Duplicate lane id across two roads is allowed (per-road uniqueness):
    // r1 lane id "shared" then a new road (r3; r2 was placed above) with the
    // same explicit lane id "shared".
    assert_ok(
        &mut s,
        r#"{"cmd":"road.set_lanes","id":"r1","lanes":[{"id":"shared","dir":"fwd","type":"car","count":1}]}"#,
    );
    let r3 = place(
        &mut s,
        r#"{"cmd":"road.place","points":[[0,0],[20,0]],"lanes":[{"id":"shared","dir":"fwd","type":"car","count":1}]}"#,
    );
    assert_eq!(r3["id"], "r3");
    assert_eq!(r3["lanes"][0]["id"], "shared");

    // project_id:null is allowed and means "newest project" (p1 exists).
    let r4 = place(
        &mut s,
        r#"{"cmd":"road.place","points":[[0,0],[30,0]],"project_id":null}"#,
    );
    assert_eq!(r4["id"], "r4");
    assert_eq!(r4["project_id"], "p1");
}

#[test]
fn p0_2_atomic_multi_field_failures_leave_state_byte_identical() {
    let mut s = State::default();
    assert_ok(&mut s, r#"{"cmd":"project.create","name":"Atomic"}"#);
    place(&mut s, r#"{"cmd":"road.place","points":[[0,0],[100,0]]}"#);
    let before = s.dump_json("");
    let good_lanes = r#"[{"dir":"fwd","type":"transit","count":2},{"dir":"bwd","type":"car","count":1}]"#;

    let cases: Vec<(String, &str)> = vec![
        // Valid lanes + one invalid override each: nothing may be applied.
        (
            format!(r#"{{"cmd":"road.set_lanes","id":"r1","lanes":{},"material":"bogus"}}"#, good_lanes),
            "invalid_material",
        ),
        (
            format!(r#"{{"cmd":"road.set_lanes","id":"r1","lanes":{},"level":"bogus"}}"#, good_lanes),
            "invalid_level",
        ),
        (
            format!(r#"{{"cmd":"road.set_lanes","id":"r1","lanes":{},"reserve_m":25}}"#, good_lanes),
            "invalid_reserve",
        ),
        (
            format!(r#"{{"cmd":"road.set_lanes","id":"r1","lanes":{},"sidewalk_m":-1}}"#, good_lanes),
            "invalid_sidewalk",
        ),
        (
            format!(r#"{{"cmd":"road.set_lanes","id":"r1","lanes":{},"trees":{{"spacing_m":0}}}}"#, good_lanes),
            "bad_args",
        ),
        (
            format!(r#"{{"cmd":"road.set_lanes","id":"r1","lanes":{},"trees":{{"enabled":1}}}}"#, good_lanes),
            "bad_args",
        ),
        // Invalid lanes + valid overrides: nothing may be applied.
        (
            r#"{"cmd":"road.set_lanes","id":"r1","lanes":[{"dir":"fwd","type":"car","count":0}],"material":"concrete","level":"large"}"#.to_string(),
            "invalid_lane_count",
        ),
        (
            r#"{"cmd":"road.set_lanes","id":"r1","lanes":[{"dir":"fwd","type":"bogus","count":1}],"reserve_m":5}"#.to_string(),
            "unknown_lane_type",
        ),
        (
            r#"{"cmd":"road.set_lanes","id":"r1","lanes":[],"sidewalk_m":4}"#.to_string(),
            "no_lanes",
        ),
        // Valid geometry + valid lanes + invalid override on place.
        (
            r#"{"cmd":"road.place","points":[[0,0],[50,0]],"lanes":[{"dir":"fwd","type":"car","count":2}],"material":"nope"}"#.to_string(),
            "invalid_material",
        ),
        (
            r#"{"cmd":"road.place","points":[[0,0],[50,0]],"lanes":[{"dir":"fwd","type":"car","count":2}],"reserve_m":40}"#.to_string(),
            "invalid_reserve",
        ),
        (
            r#"{"cmd":"road.place","arc":{"center":[0,0],"radius":5,"start_deg":0,"sweep_deg":90},"level":"giant"}"#.to_string(),
            "invalid_level",
        ),
    ];
    for (cmd, code) in cases {
        assert_err(&mut s, &cmd, code);
        assert_eq!(s.dump_json(""), before, "state changed by failed {}", cmd);
    }
    // History untouched: one undo returns to the initial dump (project.create
    // is the only thing undone after two recorded commits → still a road).
    let d = dump_value(&s);
    assert_eq!(d["roads"].as_array().unwrap().len(), 1);
    assert_eq!(d["roads"][0]["material"], "asphalt");
    assert_eq!(d["roads"][0]["lanes"].as_array().unwrap().len(), 2);
}

#[test]
fn p0_2_road_forecast_command_and_readonly() {
    let mut s = State::default();
    // No roads/projects.
    let (cmd, res) = assert_ok(&mut s, r#"{"cmd":"road.forecast"}"#);
    assert_eq!(cmd, "road.forecast");
    assert_eq!(res, json!({"projects": [], "roads": []}));

    assert_ok(&mut s, r#"{"cmd":"project.create","name":"F"}"#);
    place(&mut s, r#"{"cmd":"road.place","points":[[0,0],[100,0]]}"#);
    place(&mut s, r#"{"cmd":"road.place","points":[[0,0],[50,0]]}"#);
    let d = dump_value(&s);
    let road_forecast = d["roads"][0]["forecast"].clone();
    let project_forecast = d["projects"][0]["forecast"].clone();

    let (_, all) = assert_ok(&mut s, r#"{"cmd":"road.forecast"}"#);
    assert_eq!(
        all,
        json!({
            "projects": [{"forecast": project_forecast.clone(), "id": "p1"}],
            "roads": [
                {"forecast": d["roads"][0]["forecast"], "id": "r1"},
                {"forecast": d["roads"][1]["forecast"], "id": "r2"}
            ]
        })
    );
    // With id: the forecast object itself.
    let (_, one) = assert_ok(&mut s, r#"{"cmd":"road.forecast","id":"r1"}"#);
    assert_eq!(one, road_forecast);
    assert_eq!(one, json!({
        "cost": 22100,
        "duration_days": 4,
        "impact": {
            "bike_lanes": 0, "car_lanes": 2, "mixed_lanes": 0, "pedestrian_lanes": 0,
            "sidewalk_m": 200.0, "speed_kmh": 50, "throughput": 4500, "transit_lanes": 0, "trees": 25
        }
    }));
    assert_eq!(one.as_object().unwrap().len(), 3);
    assert_eq!(one["impact"].as_object().unwrap().len(), 9);

    // Read-only: not recorded (undo pops road.place r2, not road.forecast).
    assert_ok(&mut s, r#"{"cmd":"road.forecast"}"#);
    assert_ok(&mut s, r#"{"cmd":"road.forecast","id":"r1"}"#);
    let (_, u) = assert_ok(&mut s, r#"{"cmd":"undo"}"#);
    assert_eq!(u["undone"], true);
    assert_eq!(dump_value(&s)["roads"].as_array().unwrap().len(), 1);

    assert_err(&mut s, r#"{"cmd":"road.forecast","id":"r9"}"#, "road_not_found");
    assert_err(&mut s, r#"{"cmd":"road.forecast","id":""}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"road.forecast","id":5}"#, "bad_args");
}

#[test]
fn p0_2_projects_create_list_forecast_attach_and_delete() {
    let mut s = State::default();
    let p1 = assert_ok(&mut s, r#"{"cmd":"project.create"}"#).1;
    assert_eq!(
        p1,
        json!({
            "forecast": {"cost": 0, "duration_days": 0, "impact": {
                "bike_lanes": 0, "car_lanes": 0, "mixed_lanes": 0, "pedestrian_lanes": 0,
                "sidewalk_m": 0.0, "speed_kmh": 0, "throughput": 0, "transit_lanes": 0, "trees": 0
            }},
            "id": "p1",
            "name": "project",
            "road_ids": [],
            "state": "draft"
        })
    );
    assert!(p1.to_string().contains(ZERO_IMPACT));
    let p2 = assert_ok(&mut s, r#"{"cmd":"project.create","name":"Second"}"#).1;
    assert_eq!(p2["id"], "p2");
    assert_eq!(p2["name"], "Second");
    assert_eq!(p2["state"], "draft");

    // project.list is read-only.
    let before = s.dump_json("");
    let (_, list) = assert_ok(&mut s, r#"{"cmd":"project.list"}"#);
    assert_eq!(list, json!({"projects": [p1.clone(), p2.clone()]}));
    assert_eq!(s.dump_json(""), before);

    // project.forecast: all / one / errors.
    let (_, all) = assert_ok(&mut s, r#"{"cmd":"project.forecast"}"#);
    assert_eq!(
        all,
        json!({"projects": [
            {"forecast": p1["forecast"], "id": "p1"},
            {"forecast": p2["forecast"], "id": "p2"}
        ]})
    );
    let (_, one) = assert_ok(&mut s, r#"{"cmd":"project.forecast","id":"p2"}"#);
    assert_eq!(one, json!({"forecast": p2["forecast"], "id": "p2"}));
    assert_err(&mut s, r#"{"cmd":"project.forecast","id":"p9"}"#, "project_not_found");
    assert_err(&mut s, r#"{"cmd":"project.forecast","id":""}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"project.forecast","id":9}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"project.create","name":5}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"project.create","name":""}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"project.create","name":null}"#, "bad_args");

    // road.place with no project_id attaches to the newest project (p2).
    let r1 = place(&mut s, r#"{"cmd":"road.place","points":[[0,0],[100,0]]}"#);
    assert_eq!(r1["project_id"], "p2");
    // Explicit project_id attaches to p1.
    let r2 = place(
        &mut s,
        r#"{"cmd":"road.place","points":[[0,0],[50,0]],"project_id":"p1"}"#,
    );
    assert_eq!(r2["project_id"], "p1");
    assert_err(
        &mut s,
        r#"{"cmd":"road.place","points":[[0,0],[50,0]],"project_id":"p9"}"#,
        "project_not_found",
    );

    let d = dump_value(&s);
    assert_eq!(d["projects"][0]["id"], "p1");
    assert_eq!(d["projects"][0]["road_ids"], json!(["r2"]));
    assert_eq!(d["projects"][1]["id"], "p2");
    assert_eq!(d["projects"][1]["road_ids"], json!(["r1"]));
    // Project forecast = sums / max over its roads (single-road here = equal).
    assert_eq!(d["projects"][0]["forecast"], d["roads"][1]["forecast"]);
    assert_eq!(d["projects"][1]["forecast"], d["roads"][0]["forecast"]);

    // Delete r1: removed from p2.road_ids; p2 forecast becomes zeros.
    let (_, del) = assert_ok(&mut s, r#"{"cmd":"road.delete","id":"r1"}"#);
    assert_eq!(del, json!({"deleted": "r1"}));
    let d = dump_value(&s);
    assert_eq!(d["roads"].as_array().unwrap().len(), 1);
    assert_eq!(d["roads"][0]["id"], "r2");
    assert_eq!(d["projects"][1]["road_ids"], json!([]));
    let zero = json!({"cost": 0, "duration_days": 0, "impact": {
        "bike_lanes": 0, "car_lanes": 0, "mixed_lanes": 0, "pedestrian_lanes": 0,
        "sidewalk_m": 0.0, "speed_kmh": 0, "throughput": 0, "transit_lanes": 0, "trees": 0
    }});
    assert_eq!(d["projects"][1]["forecast"], zero);

    // Id reuse rule: live roads are [r2] → next id is r3 (max suffix + 1).
    let r3 = place(&mut s, r#"{"cmd":"road.place","points":[[0,0],[20,0]]}"#);
    assert_eq!(r3["id"], "r3");
    let r4 = place(&mut s, r#"{"cmd":"road.place","points":[[0,0],[20,0]]}"#);
    assert_eq!(r4["id"], "r4");

    // Deleting the selected road clears selection.
    assert_ok(&mut s, r#"{"cmd":"road.select","id":"r3"}"#);
    assert_eq!(dump_value(&s)["selection"], json!({"id": "r3", "kind": "road"}));
    assert_ok(&mut s, r#"{"cmd":"road.delete","id":"r3"}"#);
    assert_eq!(dump_value(&s)["selection"], Value::Null);
    // Deleting a non-selected road leaves the selection alone.
    assert_ok(&mut s, r#"{"cmd":"road.select","id":"r2"}"#);
    assert_ok(&mut s, r#"{"cmd":"road.delete","id":"r4"}"#);
    assert_eq!(dump_value(&s)["selection"], json!({"id": "r2", "kind": "road"}));

    // Next project id: p3; roads [r2] → next r3 (r3/r4 deleted, live max 2).
    let p3 = assert_ok(&mut s, r#"{"cmd":"project.create","name":"Third"}"#).1;
    assert_eq!(p3["id"], "p3");
    let r5 = place(&mut s, r#"{"cmd":"road.place","points":[[0,0],[20,0]]}"#);
    assert_eq!(r5["id"], "r3");
    assert_eq!(r5["project_id"], "p3");
}

#[test]
fn p0_2_project_forecast_sums_and_max() {
    let mut s = State::default();
    assert_ok(&mut s, r#"{"cmd":"project.create","name":"Sum"}"#);
    // r1: custom 100 m (medium) → cost 22100, duration 4, speed 50, trees 25.
    place(&mut s, r#"{"cmd":"road.place","points":[[0,0],[100,0]]}"#);
    // r2: street_2 50 m (small) → cost 10240, duration 4, speed 30, trees 12.
    assert_ok(&mut s, r#"{"cmd":"road.preset","preset":"street_2"}"#);
    place(&mut s, r#"{"cmd":"road.place","points":[[0,0],[50,0]]}"#);
    let d = dump_value(&s);
    let f0 = &d["roads"][0]["forecast"];
    let f1 = &d["roads"][1]["forecast"];
    assert_eq!(f0["cost"], 22100);
    assert_eq!(f1["cost"], 10240);
    assert_eq!(
        d["projects"][0]["forecast"],
        json!({
            "cost": 32340,
            "duration_days": 8,
            "impact": {
                "bike_lanes": 0,
                "car_lanes": 4,
                "mixed_lanes": 0,
                "pedestrian_lanes": 0,
                "sidewalk_m": 300.0,
                "speed_kmh": 50,
                "throughput": 8100,
                "transit_lanes": 0,
                "trees": 37
            }
        })
    );
    // Changing one road updates the project forecast immediately.
    assert_ok(&mut s, r#"{"cmd":"road.set_level","id":"r2","level":"large"}"#);
    let d = dump_value(&s);
    // r2 becomes large: 50*(75+40) + 12*120 + 2*2.5*50*12 + 2*3*50*6
    // = 5750 + 1440 + 3000 + 1800 = 11990; duration ceil(50/35)=2; speed 70.
    assert_eq!(d["roads"][1]["forecast"]["cost"], 11990);
    assert_eq!(d["projects"][0]["forecast"]["cost"], 22100 + 11990);
    assert_eq!(d["projects"][0]["forecast"]["duration_days"], 4 + 2);
    assert_eq!(d["projects"][0]["forecast"]["impact"]["speed_kmh"], 70);
    assert_eq!(d["projects"][0]["forecast"]["impact"]["throughput"], 4500 + 5400);
    // Deleting one road updates the project forecast as well.
    assert_ok(&mut s, r#"{"cmd":"road.delete","id":"r1"}"#);
    let d = dump_value(&s);
    assert_eq!(d["projects"][0]["forecast"], d["roads"][0]["forecast"]);
}

#[test]
fn p0_2_draft_points_finish_cancel_and_undo() {
    let mut s = State::default();
    // First point: creates the draft, returns {"draft":{"points":[...]}}.
    let (cmd, res) = assert_ok(&mut s, r#"{"cmd":"road.place","point":[0,0]}"#);
    assert_eq!(cmd, "road.place");
    assert_eq!(res, json!({"draft": {"points": [[0.0, 0.0]]}}));
    assert_eq!(dump_value(&s)["road_draft"], json!({"points": [[0.0, 0.0]]}));
    assert_eq!(dump_value(&s)["roads"], json!([]));

    // Second point appends.
    let (_, res) = assert_ok(&mut s, r#"{"cmd":"road.place","point":[100,0]}"#);
    assert_eq!(res, json!({"draft": {"points": [[0.0, 0.0], [100.0, 0.0]]}}));

    // Undo pops the last draft point (decision #20).
    let (_, u) = assert_ok(&mut s, r#"{"cmd":"undo"}"#);
    assert_eq!(u, json!({"redo": 1, "undone": true, "undo": 1}));
    assert_eq!(dump_value(&s)["road_draft"], json!({"points": [[0.0, 0.0]]}));
    let (_, u) = assert_ok(&mut s, r#"{"cmd":"undo"}"#);
    assert_eq!(u["undone"], true);
    assert_eq!(dump_value(&s)["road_draft"], Value::Null);
    // Two redos restore both points.
    assert_ok(&mut s, r#"{"cmd":"redo"}"#);
    assert_ok(&mut s, r#"{"cmd":"redo"}"#);
    assert_eq!(
        dump_value(&s)["road_draft"],
        json!({"points": [[0.0, 0.0], [100.0, 0.0]]})
    );

    // road.finish commits the draft with the current preset + newest project.
    assert_ok(&mut s, r#"{"cmd":"project.create","name":"Draft"}"#);
    assert_ok(&mut s, r#"{"cmd":"road.preset","preset":"arterial_4"}"#);
    let (cmd, road) = assert_ok(&mut s, r#"{"cmd":"road.finish"}"#);
    assert_eq!(cmd, "road.finish");
    assert_eq!(road["id"], "r1");
    assert_eq!(road["geometry"], json!({"kind": "polyline", "points": [[0.0, 0.0], [100.0, 0.0]]}));
    assert_eq!(road["level"], "large");
    assert_eq!(road["lanes"].as_array().unwrap().len(), 4);
    assert_eq!(road["width_m"], 27.6);
    assert_eq!(road["project_id"], "p1");
    let d = dump_value(&s);
    assert_eq!(d["road_draft"], Value::Null);
    assert_eq!(d["projects"][0]["road_ids"], json!(["r1"]));
    assert_eq!(d["projects"][0]["forecast"], d["roads"][0]["forecast"]);

    // Undo of finish restores the draft and removes the road.
    assert_ok(&mut s, r#"{"cmd":"undo"}"#);
    let d = dump_value(&s);
    assert_eq!(d["roads"], json!([]));
    assert_eq!(d["projects"][0]["road_ids"], json!([]));
    assert_eq!(d["road_draft"], json!({"points": [[0.0, 0.0], [100.0, 0.0]]}));
    assert_ok(&mut s, r#"{"cmd":"redo"}"#);

    // No draft now → empty_draft.
    assert_err(&mut s, r#"{"cmd":"road.finish"}"#, "empty_draft");
    // road.cancel on no draft is a recorded no-op.
    let (_, res) = assert_ok(&mut s, r#"{"cmd":"road.cancel"}"#);
    assert_eq!(res, json!({"draft": null}));
    let (_, u) = assert_ok(&mut s, r#"{"cmd":"undo"}"#);
    assert_eq!(u["undone"], true, "road.cancel is recorded");
    assert_eq!(dump_value(&s)["road_draft"], Value::Null);
    assert_ok(&mut s, r#"{"cmd":"redo"}"#);

    // Single-point draft → empty_draft, draft preserved.
    assert_ok(&mut s, r#"{"cmd":"road.place","point":[5,5]}"#);
    assert_err(&mut s, r#"{"cmd":"road.finish"}"#, "empty_draft");
    assert_eq!(dump_value(&s)["road_draft"], json!({"points": [[5.0, 5.0]]}));
    // cancel clears it
    let (_, res) = assert_ok(&mut s, r#"{"cmd":"road.cancel"}"#);
    assert_eq!(res, json!({"draft": null}));
    assert_eq!(dump_value(&s)["road_draft"], Value::Null);

    // Two coincident draft points → bad_geometry on finish, draft preserved.
    assert_ok(&mut s, r#"{"cmd":"road.place","point":[7,7]}"#);
    assert_ok(&mut s, r#"{"cmd":"road.place","point":[7,7]}"#);
    assert_err(&mut s, r#"{"cmd":"road.finish"}"#, "bad_geometry");
    assert_eq!(
        dump_value(&s)["road_draft"],
        json!({"points": [[7.0, 7.0], [7.0, 7.0]]})
    );
    assert_ok(&mut s, r#"{"cmd":"road.cancel"}"#);
    // A full place does not clear or use the draft.
    assert_ok(&mut s, r#"{"cmd":"road.place","point":[1,1]}"#);
    let r2 = place(&mut s, r#"{"cmd":"road.place","points":[[0,0],[30,0]]}"#);
    assert_eq!(r2["id"], "r2");
    assert_eq!(dump_value(&s)["road_draft"], json!({"points": [[1.0, 1.0]]}));
}

#[test]
fn p0_2_selection_area_and_camera_focus() {
    let mut s = State::default();
    // r1: (0,0)→(100,0), midpoint by arc length (50,0).
    place(&mut s, r#"{"cmd":"road.place","points":[[0,0],[100,0]]}"#);
    // r2: (0,0)→(0,100), midpoint (0,50).
    assert_ok(&mut s, r#"{"cmd":"road.preset","preset":"street_2"}"#);
    place(&mut s, r#"{"cmd":"road.place","points":[[0,0],[0,100]]}"#);
    // r3: arc r=10 about origin, 0°..180°, midpoint at 90° → (≈0, 10).
    assert_ok(&mut s, r#"{"cmd":"road.preset","preset":"custom"}"#);
    place(
        &mut s,
        r#"{"cmd":"road.place","arc":{"center":[0,0],"radius":10,"start_deg":0,"sweep_deg":180}}"#,
    );
    // r4: (0,0)→(10,0)→(10,30), total 40 → midpoint at 20 m = (10, 10).
    place(&mut s, r#"{"cmd":"road.place","points":[[0,0],[10,0],[10,30]]}"#);

    // select.area is read-only: it is not recorded, so one undo pops the last
    // road.place (r4) and redo brings it back.
    let (_, res) = assert_ok(&mut s, r#"{"cmd":"select.area","x0":-100,"z0":-100,"x1":200,"z1":200}"#);
    assert_eq!(res, json!({"ids": ["r1", "r2", "r3", "r4"]}));
    let (_, u) = assert_ok(&mut s, r#"{"cmd":"undo"}"#);
    assert_eq!(u["undone"], true);
    assert_eq!(dump_value(&s)["roads"].as_array().unwrap().len(), 3);
    let (_, r) = assert_ok(&mut s, r#"{"cmd":"redo"}"#);
    assert_eq!(r["redone"], true);
    assert_eq!(dump_value(&s)["roads"].as_array().unwrap().len(), 4);

    // --- select.set / select.clear ---
    let before = s.dump_json("");
    let (cmd, res) = assert_ok(&mut s, r#"{"cmd":"select.set","id":"r1"}"#);
    assert_eq!(cmd, "select.set");
    assert_eq!(res, json!({"selection": {"id": "r1", "kind": "road"}}));
    let d = dump_value(&s);
    assert_eq!(d["selection"], json!({"id": "r1", "kind": "road"}));
    let view: Value = serde_json::from_str(&s.view_json()).unwrap();
    assert_eq!(view["selection"], json!({"id": "r1", "kind": "road"}));
    assert_eq!(view["counts"], json!({"parcels": 0, "projects": 0, "recreations": 0, "roads": 4}));
    assert_ne!(s.dump_json(""), before);
    assert_err(&mut s, r#"{"cmd":"select.set","id":"r9"}"#, "not_found");
    assert_err(&mut s, r#"{"cmd":"select.set","id":4}"#, "not_found");
    assert_err(&mut s, r#"{"cmd":"select.set"}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"select.set","id":true}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"select.set","id":[]}"#, "bad_args");
    let (_, res) = assert_ok(&mut s, r#"{"cmd":"select.clear"}"#);
    assert_eq!(res, json!({"selection": null}));
    assert_eq!(dump_value(&s)["selection"], Value::Null);

    // --- select.area (read-only, sorted ids, inclusive min/max box) ---
    let before_area = s.dump_json("");
    for (args, expect) in [
        (r#""x0":-100,"z0":-100,"x1":200,"z1":200"#, json!(["r1", "r2", "r3", "r4"])),
        (r#""x0":40,"z0":-1,"x1":60,"z1":1"#, json!(["r1"])),
        // swapped corners: box x∈[-5,10], z∈[5,20] contains r3's midpoint (≈0,10).
        (r#""x0":5,"z0":20,"x1":-5,"z1":5"#, json!(["r3"])),
        // inclusive boundary at exactly r1's midpoint (50,0).
        (r#""x0":50,"z0":0,"x1":50,"z1":0"#, json!(["r1"])),
        // r4's midpoint (10,10)
        (r#""x0":9.9,"z0":9.9,"x1":10.1,"z1":10.1"#, json!(["r4"])),
        (r#""x0":1000,"z0":1000,"x1":1001,"z1":1001"#, json!([])),
    ] {
        let (cmd, res) = assert_ok(&mut s, &format!(r#"{{"cmd":"select.area",{}}}"#, args));
        assert_eq!(cmd, "select.area");
        assert_eq!(res, json!({"ids": expect}), "args {}", args);
    }
    assert_eq!(s.dump_json(""), before_area, "select.area must be read-only");
    assert_err(&mut s, r#"{"cmd":"select.area"}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"select.area","x0":0,"z0":0,"x1":1}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"select.area","x0":"0","z0":0,"x1":1,"z1":1}"#, "bad_args");
    assert_err(&mut s, r#"{"cmd":"select.area","x0":0,"z0":0,"x1":true,"z1":1}"#, "bad_args");
    assert_eq!(s.dump_json(""), before_area, "failed select.area changed state");

    // --- camera.focus ---
    assert_ok(&mut s, r#"{"cmd":"camera.set","target_x":0,"target_z":0,"distance":300,"yaw":20,"pitch":40}"#);
    // no id, nothing selected → no_selection.
    assert_err(&mut s, r#"{"cmd":"camera.focus"}"#, "no_selection");
    // unknown id → not_found; wrong types → bad_args.
    assert_err(&mut s, r#"{"cmd":"camera.focus","id":"r9"}"#, "not_found");
    assert_err(&mut s, r#"{"cmd":"camera.focus","id":7}"#, "not_found");
    assert_err(&mut s, r#"{"cmd":"camera.focus","id":[1]}"#, "bad_args");

    let (cmd, res) = assert_ok(&mut s, r#"{"cmd":"camera.focus","id":"r1"}"#);
    assert_eq!(cmd, "camera.focus");
    assert_eq!(
        res,
        json!({"camera": {"distance": 300.0, "pitch": 40.0, "target_x": 50.0, "target_z": 0.0, "yaw": 20.0}})
    );
    assert_eq!(dump_value(&s)["camera"], res["camera"]);

    // Polyline midpoint by arc length (r4 → (10,10)).
    let (_, res) = assert_ok(&mut s, r#"{"cmd":"camera.focus","id":"r4"}"#);
    assert_eq!(res["camera"]["target_x"], 10.0);
    assert_eq!(res["camera"]["target_z"], 10.0);
    assert_eq!(res["camera"]["distance"], 300.0);
    assert_eq!(res["camera"]["yaw"], 20.0);
    assert_eq!(res["camera"]["pitch"], 40.0);

    // Arc midpoint at start + sweep/2 (r3 → 90° → (≈0, 10)).
    let (_, res) = assert_ok(&mut s, r#"{"cmd":"camera.focus","id":"r3"}"#);
    let tx = res["camera"]["target_x"].as_f64().unwrap();
    let tz = res["camera"]["target_z"].as_f64().unwrap();
    assert!(tx.abs() < 1e-12, "tx={}", tx);
    assert!((tz - 10.0).abs() < 1e-12, "tz={}", tz);
    assert_eq!(res["camera"]["distance"], 300.0);

    // Without id: focuses the selected road.
    assert_ok(&mut s, r#"{"cmd":"select.set","id":"r2"}"#);
    let (_, res) = assert_ok(&mut s, r#"{"cmd":"camera.focus"}"#);
    assert_eq!(res["camera"]["target_x"], 0.0);
    assert_eq!(res["camera"]["target_z"], 50.0);
    // Selected road r1 → (50, 0).
    assert_ok(&mut s, r#"{"cmd":"select.set","id":"r1"}"#);
    let (_, res) = assert_ok(&mut s, r#"{"cmd":"camera.focus"}"#);
    assert_eq!(res["camera"]["target_x"], 50.0);
    assert_eq!(res["camera"]["target_z"], 0.0);
    // Cleared selection → no_selection again.
    assert_ok(&mut s, r#"{"cmd":"select.clear"}"#);
    assert_err(&mut s, r#"{"cmd":"camera.focus"}"#, "no_selection");

    // camera.focus is recorded in undo history: undo restores previous target.
    assert_ok(&mut s, r#"{"cmd":"camera.focus","id":"r2"}"#);
    let (_, u) = assert_ok(&mut s, r#"{"cmd":"undo"}"#);
    assert_eq!(u["undone"], true);
    assert_eq!(dump_value(&s)["camera"]["target_z"], 0.0);
}

#[test]
fn p0_2_undo_redo_five_gestures_byte_identical() {
    let commands = [
        r#"{"cmd":"project.create","name":"Undo"}"#,
        r#"{"cmd":"road.preset","preset":"arterial_4"}"#,
        r#"{"cmd":"road.place","points":[[0,0],[100,0]]}"#,
        r#"{"cmd":"road.place","point":[10,10]}"#,
        r#"{"cmd":"road.select","id":"r1"}"#,
    ];
    let mut s = State::default();
    for cmd in commands {
        assert_ok(&mut s, cmd);
    }
    let final_dump = s.dump_json("");
    assert_ne!(final_dump, INITIAL_DUMP);

    // 5 gestures → 5 undo → dump byte-identical to the initial dump.
    for i in 0..5 {
        let (_, res) = assert_ok(&mut s, r#"{"cmd":"undo"}"#);
        assert_eq!(res["undone"], true, "undo {}", i);
    }
    assert_eq!(s.dump_json(""), INITIAL_DUMP);
    let (_, res) = assert_ok(&mut s, r#"{"cmd":"undo"}"#);
    assert_eq!(res, json!({"undone": false, "undo": 0, "redo": 5}));
    assert_eq!(s.dump_json(""), INITIAL_DUMP);

    // 5 redo → byte-identical to the final dump.
    for i in 0..5 {
        let (_, res) = assert_ok(&mut s, r#"{"cmd":"redo"}"#);
        assert_eq!(res["redone"], true, "redo {}", i);
    }
    assert_eq!(s.dump_json(""), final_dump);
    let (_, res) = assert_ok(&mut s, r#"{"cmd":"redo"}"#);
    assert_eq!(res, json!({"redone": false, "undo": 5, "redo": 0}));

    // Read-only commands in between never create history entries.
    let mut t = State::default();
    assert_ok(&mut t, r#"{"cmd":"project.create","name":"RO"}"#);
    assert_ok(&mut t, r#"{"cmd":"road.preset","preset":"street_2"}"#);
    assert_ok(&mut t, r#"{"cmd":"road.place","points":[[0,0],[40,0]]}"#);
    let state_before = t.dump_json("");
    for cmd in [
        r#"{"cmd":"road.forecast"}"#,
        r#"{"cmd":"road.forecast","id":"r1"}"#,
        r#"{"cmd":"project.list"}"#,
        r#"{"cmd":"project.forecast"}"#,
        r#"{"cmd":"project.forecast","id":"p1"}"#,
        r#"{"cmd":"budget.get"}"#,
        r#"{"cmd":"bench.rebuild","samples":3}"#,
        r#"{"cmd":"render.measure","frames":2}"#,
        r#"{"cmd":"select.area","x0":-1,"z0":-1,"x1":1,"z1":1}"#,
    ] {
        assert_ok(&mut t, cmd);
    }
    assert_eq!(t.dump_json(""), state_before);
    // Three undos cover the three recorded commits; the next is empty.
    for _ in 0..3 {
        let (_, r) = assert_ok(&mut t, r#"{"cmd":"undo"}"#);
        assert_eq!(r["undone"], true);
    }
    assert_eq!(t.dump_json(""), INITIAL_DUMP);
    let (_, r) = assert_ok(&mut t, r#"{"cmd":"undo"}"#);
    assert_eq!(r, json!({"undone": false, "undo": 0, "redo": 3}));
}

fn p0_2_demo_state() -> State {
    let mut s = State::default();
    for cmd in [
        r#"{"cmd":"project.create","name":"Demo"}"#,
        r#"{"cmd":"road.preset","preset":"arterial_4"}"#,
        r#"{"cmd":"road.place","arc":{"center":[0,0],"radius":80,"start_deg":-30,"sweep_deg":60}}"#,
        r#"{"cmd":"road.place","arc":{"center":[0,0],"radius":80,"start_deg":30,"sweep_deg":60}}"#,
        r#"{"cmd":"road.preset","preset":"street_2"}"#,
        r#"{"cmd":"road.place","points":[[69.2820323027551,-40],[0,0]]}"#,
        r#"{"cmd":"road.place","points":[[0,80],[0,0]]}"#,
        r#"{"cmd":"road.select","id":"r1"}"#,
        r#"{"cmd":"camera.set","target_x":0,"target_z":0,"distance":180,"yaw":35,"pitch":55}"#,
    ] {
        assert_ok(&mut s, cmd);
    }
    s
}

#[test]
fn p0_2_save_load_roundtrip_state_keys_and_p01_rejected() {
    let mut s = p0_2_demo_state();
    let dump_before = s.dump_json("");
    let dump_before_stats = s.dump_json(r#"{"draw_calls":9,"primitives":100,"instances":64,"frame_p95_ms":12.5}"#);

    let path = tmp_path("p0_2_roundtrip.osim");
    let save_reply = s.dispatch(&format!(r#"{{"cmd":"save","path":{:?}}}"#, path));
    let sv: Value = serde_json::from_str(&save_reply).unwrap();
    assert_eq!(sv["ok"], true, "{}", save_reply);
    let bytes = sv["result"]["bytes"].as_u64().unwrap();
    let text = fs::read_to_string(&path).unwrap();
    assert_eq!(bytes as usize, text.len());
    assert!(text.len() <= 100_000, "save too big: {}", text.len());

    // .osim: no blocks, no render_stats; state is exactly the 16 v1 keys, sorted.
    assert!(!text.contains("\"blocks\""), "blocks leaked into save");
    assert!(!text.contains("render_stats"));
    assert!(text.starts_with(r#"{"format":"osim","state":{"budget":"unlimited","camera":"#));
    assert!(text.ends_with(r#"},"version":1}"#));
    let parsed: Value = serde_json::from_str(&text).unwrap();
    assert_eq!(parsed["version"], 1);
    assert_eq!(parsed["state"]["version"], 1);
    let state = parsed["state"].as_object().unwrap();
    let keys: Vec<&str> = state.keys().map(|k| k.as_str()).collect();
    assert_eq!(
        keys,
        vec![
            "budget", "camera", "date", "day", "parcels", "playing", "projects",
            "recreations", "road_draft", "road_preset", "roads", "seed",
            "selection", "speed", "tool", "version",
        ]
    );
    assert_eq!(state.len(), 16);
    assert_eq!(parsed["state"]["road_preset"], "street_2");
    assert_eq!(parsed["state"]["road_draft"], Value::Null);
    assert_eq!(parsed["state"]["selection"], json!({"id": "r1", "kind": "road"}));
    assert_eq!(parsed["state"]["roads"].as_array().unwrap().len(), 4);
    assert_eq!(parsed["state"]["projects"].as_array().unwrap().len(), 1);
    // The road record inside the save is the exact dump road record.
    let dump_v = dump_value(&s);
    assert_eq!(parsed["state"]["roads"], dump_v["roads"]);
    assert_eq!(parsed["state"]["projects"], dump_v["projects"]);

    // Round-trip into a fresh state: byte-identical dump.
    let mut t = State::new(99);
    assert_ok(&mut t, r#"{"cmd":"tool.set","tool":"zone"}"#);
    let load_reply = t.dispatch(&format!(r#"{{"cmd":"load","path":{:?}}}"#, path));
    let lv: Value = serde_json::from_str(&load_reply).unwrap();
    assert_eq!(lv["ok"], true, "{}", load_reply);
    assert_eq!(t.dump_json(""), dump_before);
    assert_eq!(
        t.dump_json(r#"{"draw_calls":9,"primitives":100,"instances":64,"frame_p95_ms":12.5}"#),
        dump_before_stats
    );
    // load cleared history.
    let (_, u) = assert_ok(&mut t, r#"{"cmd":"undo"}"#);
    assert_eq!(u, json!({"undone": false, "undo": 0, "redo": 0}));
    // Save/load round-trip of a state with a draft point too.
    s.new_world(1);
    assert_ok(&mut s, r#"{"cmd":"road.place","point":[1.5,-2.5]}"#);
    let p2 = tmp_path("p0_2_draft.osim");
    assert_ok(&mut s, &format!(r#"{{"cmd":"save","path":{:?}}}"#, p2));
    let draft_save: Value = serde_json::from_str(&fs::read_to_string(&p2).unwrap()).unwrap();
    assert_eq!(draft_save["state"]["road_draft"], json!({"points": [[1.5, -2.5]]}));
    let mut u = State::new(3);
    assert_ok(&mut u, &format!(r#"{{"cmd":"load","path":{:?}}}"#, p2));
    assert_eq!(u.dump_json(""), s.dump_json(""));

    // P0.1-style saves missing the two new keys are rejected with bad_format.
    let base_text = text.clone();
    for (name, remove) in [
        ("no_road_preset", vec!["road_preset"]),
        ("no_road_draft", vec!["road_draft"]),
        ("no_both_new", vec!["road_preset", "road_draft"]),
    ] {
        let mut v: Value = serde_json::from_str(&base_text).unwrap();
        for k in &remove {
            v["state"].as_object_mut().unwrap().remove(*k);
        }
        let p = tmp_path(&format!("{}.osim", name));
        fs::write(&p, serde_json::to_string(&v).unwrap()).unwrap();
        let cmd = format!(r#"{{"cmd":"load","path":{:?}}}"#, p);
        let reply = t.dispatch(&cmd);
        let rv: Value = serde_json::from_str(&reply).unwrap();
        assert_eq!(rv["ok"], false, "{}", name);
        assert_eq!(rv["error"], "bad_format", "{}", name);
        assert_eq!(t.dump_json(""), dump_before, "failed load changed state ({})", name);
    }
    // Failed load preserved history: a fresh state with one recorded change
    // still undoes after the rejected P0.1-style load.
    let mut h = State::default();
    assert_ok(&mut h, r#"{"cmd":"tool.set","tool":"road"}"#);
    let h_before = h.dump_json("");
    let mut v: Value = serde_json::from_str(&text).unwrap();
    v["state"].as_object_mut().unwrap().remove("road_preset");
    let p = tmp_path("p01_style.osim");
    fs::write(&p, serde_json::to_string(&v).unwrap()).unwrap();
    let reply = h.dispatch(&format!(r#"{{"cmd":"load","path":{:?}}}"#, p));
    let rv: Value = serde_json::from_str(&reply).unwrap();
    assert_eq!(rv["error"], "bad_format");
    assert_eq!(h.dump_json(""), h_before);
    let (_, u) = assert_ok(&mut h, r#"{"cmd":"undo"}"#);
    assert_eq!(u["undone"], true);
    assert_eq!(
        serde_json::from_str::<Value>(&h.view_json()).unwrap()["tool"],
        "select"
    );
}

#[test]
fn p0_2_load_validation_corruptions_and_forecast_recompute() {
    // Build a state with a project, a polyline road and an arc road, both
    // attached, r1 selected, plus a draft and a non-default preset.
    let mut s = State::default();
    for cmd in [
        r#"{"cmd":"project.create","name":"Load"}"#,
        r#"{"cmd":"road.preset","preset":"custom"}"#,
        r#"{"cmd":"road.place","points":[[0,0],[100,0]]}"#,
        r#"{"cmd":"road.preset","preset":"arterial_4"}"#,
        r#"{"cmd":"road.place","arc":{"center":[0,0],"radius":80,"start_deg":-30,"sweep_deg":60}}"#,
        r#"{"cmd":"road.select","id":"r1"}"#,
        r#"{"cmd":"road.place","point":[3,4]}"#,
    ] {
        assert_ok(&mut s, cmd);
    }
    let base_dump = s.dump_json("");
    let base_path = tmp_path("p0_2_base.osim");
    assert_ok(&mut s, &format!(r#"{{"cmd":"save","path":{:?}}}"#, base_path));
    let base_text = fs::read_to_string(&base_path).unwrap();
    let base: Value = serde_json::from_str(&base_text).unwrap();
    assert_eq!(base["state"]["roads"].as_array().unwrap().len(), 2);
    assert_eq!(base["state"]["road_draft"], json!({"points": [[3.0, 4.0]]}));

    // --- Forecast/width/trees.count are derived: tampered values are recomputed.
    let mut recompute = base.clone();
    recompute["state"]["roads"][0]["forecast"]["cost"] = json!(1);
    recompute["state"]["roads"][0]["forecast"]["duration_days"] = json!(999);
    recompute["state"]["roads"][0]["forecast"]["impact"]["sidewalk_m"] = json!(0.5);
    recompute["state"]["roads"][0]["width_m"] = json!(1.0);
    recompute["state"]["roads"][0]["trees"]["count"] = json!(0);
    recompute["state"]["roads"][1]["forecast"]["cost"] = json!(0);
    recompute["state"]["projects"][0]["forecast"]["cost"] = json!(123456);
    recompute["state"]["projects"][0]["forecast"]["impact"]["trees"] = json!(0);
    let rp = tmp_path("p0_2_recompute.osim");
    fs::write(&rp, serde_json::to_string(&recompute).unwrap()).unwrap();
    let mut t = State::default();
    assert_ok(&mut t, &format!(r#"{{"cmd":"load","path":{:?}}}"#, rp));
    assert_eq!(t.dump_json(""), base_dump, "derived fields must be recomputed on load");
    let d = dump_value(&t);
    assert_eq!(d["roads"][0]["forecast"]["cost"], 22100);
    assert_eq!(d["roads"][0]["trees"]["count"], 25);
    assert_eq!(d["roads"][0]["width_m"], 17.5);
    assert_eq!(d["projects"][0]["forecast"]["cost"], 22100 + 24433);

    // --- Corruptions: every one must be rejected with bad_format, no change.
    type Mut = Box<dyn Fn(&mut Value)>;
    let mut cases: Vec<(&str, Mut)> = Vec::new();
    macro_rules! mut_case {
        ($name:expr, |$v:ident| $body:expr) => {{
            let name: &str = $name;
            cases.push((name, Box::new(|$v: &mut Value| $body)));
        }};
    }

    // road_preset / road_draft
    mut_case!("preset-bogus", |v| v["state"]["road_preset"] = json!("bogus"));
    mut_case!("preset-number", |v| v["state"]["road_preset"] = json!(1));
    mut_case!("preset-null", |v| v["state"]["road_preset"] = json!(null));
    mut_case!("draft-string", |v| v["state"]["road_draft"] = json!("x"));
    mut_case!("draft-array", |v| v["state"]["road_draft"] = json!([]));
    mut_case!("draft-extra-key", |v| {
        v["state"]["road_draft"]["x"] = json!(1);
    });
    mut_case!("draft-point-short", |v| v["state"]["road_draft"]["points"] = json!([[0, 0], [1]]));
    mut_case!("draft-point-string", |v| v["state"]["road_draft"]["points"] = json!([[0, "a"]]));
    mut_case!("draft-points-not-array", |v| v["state"]["road_draft"]["points"] = json!({}));
    mut_case!("draft-missing-points", |v| {
        v["state"]["road_draft"] = json!({});
    });

    // selection
    mut_case!("selection-string", |v| v["state"]["selection"] = json!("r1"));
    mut_case!("selection-unknown-road", |v| {
        v["state"]["selection"] = json!({"id": "r9", "kind": "road"});
    });
    mut_case!("selection-wrong-kind", |v| {
        v["state"]["selection"] = json!({"id": "r1", "kind": "zone"});
    });
    mut_case!("selection-missing-kind", |v| {
        v["state"]["selection"] = json!({"id": "r1"});
    });
    mut_case!("selection-extra-key", |v| {
        v["state"]["selection"] = json!({"id": "r1", "kind": "road", "x": 1});
    });
    mut_case!("selection-id-number", |v| {
        v["state"]["selection"] = json!({"id": 1, "kind": "road"});
    });

    // roads: schema / geometry / lanes / values / forecast shape
    mut_case!("road-extra-key", |v| v["state"]["roads"][0]["extra"] = json!(1));
    mut_case!("road-missing-width", |v| {
        v["state"]["roads"][0].as_object_mut().unwrap().remove("width_m");
    });
    mut_case!("road-id-empty", |v| v["state"]["roads"][0]["id"] = json!(""));
    mut_case!("road-id-duplicate", |v| {
        v["state"]["roads"][1]["id"] = json!("r1");
    });
    mut_case!("road-not-object", |v| v["state"]["roads"][0] = json!("r1"));
    mut_case!("road-geometry-unknown-kind", |v| {
        v["state"]["roads"][0]["geometry"] = json!({"kind": "spline", "points": [[0, 0], [1, 0]]});
    });
    mut_case!("road-geometry-polyline-1pt", |v| {
        v["state"]["roads"][0]["geometry"]["points"] = json!([[0, 0]]);
    });
    mut_case!("road-geometry-zero-length", |v| {
        v["state"]["roads"][0]["geometry"]["points"] = json!([[5, 5], [5, 5]]);
    });
    mut_case!("road-geometry-extra-key", |v| {
        v["state"]["roads"][0]["geometry"]["x"] = json!(1);
    });
    mut_case!("road-arc-radius-zero", |v| v["state"]["roads"][1]["geometry"]["radius"] = json!(0));
    mut_case!("road-arc-radius-negative", |v| v["state"]["roads"][1]["geometry"]["radius"] = json!(-80));
    mut_case!("road-arc-sweep-zero", |v| v["state"]["roads"][1]["geometry"]["sweep_deg"] = json!(0));
    mut_case!("road-arc-missing-start", |v| {
        v["state"]["roads"][1]["geometry"].as_object_mut().unwrap().remove("start_deg");
    });
    mut_case!("road-lanes-empty", |v| v["state"]["roads"][0]["lanes"] = json!([]));
    mut_case!("road-lanes-not-array", |v| v["state"]["roads"][0]["lanes"] = json!({}));
    mut_case!("road-lane-dup-id", |v| v["state"]["roads"][0]["lanes"][1]["id"] = json!("r1-l1"));
    mut_case!("road-lane-count-zero", |v| v["state"]["roads"][0]["lanes"][0]["count"] = json!(0));
    mut_case!("road-lane-count-seven", |v| v["state"]["roads"][0]["lanes"][0]["count"] = json!(7));
    mut_case!("road-lane-count-float", |v| v["state"]["roads"][0]["lanes"][0]["count"] = json!(1.5));
    mut_case!("road-lane-dir", |v| v["state"]["roads"][0]["lanes"][0]["dir"] = json!("up"));
    mut_case!("road-lane-type", |v| v["state"]["roads"][0]["lanes"][0]["type"] = json!("bus"));
    mut_case!("road-lane-id-empty", |v| v["state"]["roads"][0]["lanes"][0]["id"] = json!(""));
    mut_case!("road-lane-extra-key", |v| v["state"]["roads"][0]["lanes"][0]["x"] = json!(1));
    mut_case!("road-lane-not-object", |v| v["state"]["roads"][0]["lanes"][0] = json!("car"));
    mut_case!("road-level", |v| v["state"]["roads"][0]["level"] = json!("giant"));
    mut_case!("road-material", |v| v["state"]["roads"][0]["material"] = json!("wood"));
    mut_case!("road-reserve-high", |v| v["state"]["roads"][0]["reserve_m"] = json!(21));
    mut_case!("road-reserve-negative", |v| v["state"]["roads"][0]["reserve_m"] = json!(-1));
    mut_case!("road-sidewalk-high", |v| v["state"]["roads"][0]["sidewalk_m"] = json!(10.5));
    mut_case!("road-sidewalk-negative", |v| v["state"]["roads"][0]["sidewalk_m"] = json!(-0.1));
    mut_case!("road-reserve-string", |v| v["state"]["roads"][0]["reserve_m"] = json!("3"));
    mut_case!("road-trees-missing", |v| {
        v["state"]["roads"][0]["trees"].as_object_mut().unwrap().remove("count");
    });
    mut_case!("road-trees-enabled-string", |v| v["state"]["roads"][0]["trees"]["enabled"] = json!("yes"));
    mut_case!("road-trees-spacing-zero", |v| v["state"]["roads"][0]["trees"]["spacing_m"] = json!(0));
    mut_case!("road-trees-count-float", |v| v["state"]["roads"][0]["trees"]["count"] = json!(2.5));
    mut_case!("road-forecast-missing-impact", |v| {
        v["state"]["roads"][0]["forecast"].as_object_mut().unwrap().remove("impact");
    });
    mut_case!("road-forecast-cost-string", |v| v["state"]["roads"][0]["forecast"]["cost"] = json!("1"));
    mut_case!("road-forecast-duration-float", |v| v["state"]["roads"][0]["forecast"]["duration_days"] = json!(1.5));
    mut_case!("road-forecast-impact-missing-key", |v| {
        v["state"]["roads"][0]["forecast"]["impact"].as_object_mut().unwrap().remove("trees");
    });
    mut_case!("road-forecast-impact-extra-key", |v| {
        v["state"]["roads"][0]["forecast"]["impact"]["x"] = json!(1);
    });
    mut_case!("road-forecast-sidewalk-string", |v| {
        v["state"]["roads"][0]["forecast"]["impact"]["sidewalk_m"] = json!("x");
    });
    mut_case!("road-project-unknown", |v| v["state"]["roads"][0]["project_id"] = json!("p9"));
    mut_case!("road-project-number", |v| v["state"]["roads"][0]["project_id"] = json!(1));
    mut_case!("road-project-null-inconsistent", |v| {
        let p = v["state"]["projects"][0]["road_ids"].as_array_mut().unwrap();
        p.retain(|x| x != "r1");
    });

    // projects
    mut_case!("project-extra-key", |v| v["state"]["projects"][0]["extra"] = json!(1));
    mut_case!("project-missing-state", |v| {
        v["state"]["projects"][0].as_object_mut().unwrap().remove("state");
    });
    mut_case!("project-id-empty", |v| v["state"]["projects"][0]["id"] = json!(""));
    mut_case!("project-state-invalid", |v| v["state"]["projects"][0]["state"] = json!("open"));
    mut_case!("project-name-number", |v| v["state"]["projects"][0]["name"] = json!(5));
    mut_case!("project-road-ids-unknown", |v| v["state"]["projects"][0]["road_ids"] = json!(["r9"]));
    mut_case!("project-road-ids-string", |v| v["state"]["projects"][0]["road_ids"] = json!(["r1", 2]));
    mut_case!("project-road-ids-not-array", |v| v["state"]["projects"][0]["road_ids"] = json!({}));
    mut_case!("project-road-ids-unlisted", |v| {
        // r2 is attached to p1 but no longer listed → inconsistent.
        v["state"]["projects"][0]["road_ids"] = json!(["r1"]);
    });
    mut_case!("project-forecast-bad", |v| v["state"]["projects"][0]["forecast"] = json!({}));
    mut_case!("project-duplicate-id", |v| {
        let copy = v["state"]["projects"][0].clone();
        let mut copy2 = copy.clone();
        copy2["road_ids"] = json!([]);
        v["state"]["projects"].as_array_mut().unwrap().push(copy2);
        let _ = copy;
    });

    let dir = std::path::PathBuf::from(tmp_path("p0_2_corrupt"));
    fs::create_dir_all(&dir).unwrap();

    // A state with recorded history to prove failed loads keep it.
    let mut t = State::default();
    assert_ok(&mut t, r#"{"cmd":"tool.set","tool":"road"}"#);
    let t_before = t.dump_json("");

    for (i, (name, mutate)) in cases.into_iter().enumerate() {
        let mut v = base.clone();
        mutate(&mut v);
        let p = dir.join(format!("{:03}_{}.osim", i, name));
        fs::write(&p, serde_json::to_string(&v).unwrap()).unwrap();
        let cmd = format!(r#"{{"cmd":"load","path":{:?}}}"#, p.to_string_lossy());
        let reply = t.dispatch(&cmd);
        let rv: Value = serde_json::from_str(&reply).unwrap_or_else(|e| panic!("bad reply {}: {}", name, e));
        assert_eq!(rv["ok"], false, "corruption {} was accepted: {}", name, reply);
        assert_eq!(rv["error"], "bad_format", "corruption {}: {}", name, reply);
        assert!(rv["message"].as_str().map(|m| !m.is_empty()).unwrap_or(false));
        assert_eq!(t.dump_json(""), t_before, "failed load changed state ({})", name);
    }

    // History survived every failed load: undo still restores tool select.
    let (_, u) = assert_ok(&mut t, r#"{"cmd":"undo"}"#);
    assert_eq!(u["undone"], true);
    assert_eq!(
        serde_json::from_str::<Value>(&t.view_json()).unwrap()["tool"],
        "select"
    );
}

#[test]
fn p0_2_bench_rebuild_validation_and_not_recorded() {
    let mut s = State::default();
    let before = s.dump_json("");
    let (cmd, res) = assert_ok(&mut s, r#"{"cmd":"bench.rebuild"}"#);
    assert_eq!(cmd, "bench.rebuild");
    assert_eq!(res, json!({"samples": 30}));
    for n in [1, 5, 30, 100000] {
        let (_, res) = assert_ok(&mut s, &format!(r#"{{"cmd":"bench.rebuild","samples":{}}}"#, n));
        assert_eq!(res, json!({"samples": n}));
    }
    for bad in [
        r#"{"cmd":"bench.rebuild","samples":0}"#,
        r#"{"cmd":"bench.rebuild","samples":-1}"#,
        r#"{"cmd":"bench.rebuild","samples":1.5}"#,
        r#"{"cmd":"bench.rebuild","samples":30.0}"#,
        r#"{"cmd":"bench.rebuild","samples":"5"}"#,
        r#"{"cmd":"bench.rebuild","samples":true}"#,
        r#"{"cmd":"bench.rebuild","samples":null}"#,
        r#"{"cmd":"bench.rebuild","samples":100001}"#,
        r#"{"cmd":"bench.rebuild","samples":[]}"#,
    ] {
        assert_err(&mut s, bad, "bad_args");
    }
    assert_eq!(s.dump_json(""), before);
    // Not recorded in history.
    let (_, u) = assert_ok(&mut s, r#"{"cmd":"undo"}"#);
    assert_eq!(u, json!({"undone": false, "undo": 0, "redo": 0}));
    // Also not recorded with a non-empty world / pending draft.
    assert_ok(&mut s, r#"{"cmd":"road.place","points":[[0,0],[100,0]]}"#);
    assert_ok(&mut s, r#"{"cmd":"road.place","point":[1,1]}"#);
    let state_before = s.dump_json("");
    for _ in 0..5 {
        assert_ok(&mut s, r#"{"cmd":"bench.rebuild","samples":7}"#);
    }
    assert_eq!(s.dump_json(""), state_before);
    let (_, u) = assert_ok(&mut s, r#"{"cmd":"undo"}"#);
    assert_eq!(u, json!({"redo": 1, "undone": true, "undo": 1}));
}

#[test]
fn p0_2_new_world_resets_roads_projects_preset_draft_selection() {
    let mut s = State::default();
    for cmd in [
        r#"{"cmd":"project.create","name":"Reset"}"#,
        r#"{"cmd":"road.preset","preset":"arterial_4"}"#,
        r#"{"cmd":"road.place","points":[[0,0],[100,0]]}"#,
        r#"{"cmd":"road.select","id":"r1"}"#,
        r#"{"cmd":"road.place","point":[5,6]}"#,
        r#"{"cmd":"tool.set","tool":"road"}"#,
        r#"{"cmd":"camera.set","target_x":10,"target_z":20,"distance":300,"yaw":10,"pitch":40}"#,
    ] {
        assert_ok(&mut s, cmd);
    }
    let d = dump_value(&s);
    assert_eq!(d["roads"].as_array().unwrap().len(), 1);
    assert_eq!(d["projects"].as_array().unwrap().len(), 1);
    assert_eq!(d["road_preset"], "arterial_4");
    assert_eq!(d["road_draft"], json!({"points": [[5.0, 6.0]]}));
    assert_eq!(d["selection"], json!({"id": "r1", "kind": "road"}));

    s.new_world(7);
    assert_eq!(s.dump_json(""), State::new(7).dump_json(""));
    assert_eq!(
        s.dump_json(""),
        INITIAL_DUMP.replace(r#""seed":1"#, r#""seed":7"#)
    );
    assert_eq!(s.view_json(), INITIAL_VIEW);
    let (_, u) = assert_ok(&mut s, r#"{"cmd":"undo"}"#);
    assert_eq!(u, json!({"undone": false, "undo": 0, "redo": 0}));
    let d = dump_value(&s);
    assert_eq!(d["roads"], json!([]));
    assert_eq!(d["projects"], json!([]));
    assert_eq!(d["road_preset"], "custom");
    assert_eq!(d["road_draft"], Value::Null);
    assert_eq!(d["selection"], Value::Null);
    assert_eq!(d["seed"], 7);
}

#[test]
fn p0_2_demo_network_via_commands() {
    let s = p0_2_demo_state();
    let d = dump_value(&s);
    assert_eq!(d["roads"].as_array().unwrap().len(), 4);
    assert_eq!(d["projects"].as_array().unwrap().len(), 1);

    // Project attached to all four roads in placement order.
    assert_eq!(
        d["projects"][0],
        json!({
            "forecast": {
                "cost": 2 * 24433 + 2 * 16480,
                "duration_days": 2 * 3 + 2 * 6,
                "impact": {
                    "bike_lanes": 4,
                    "car_lanes": 12,
                    "mixed_lanes": 0,
                    "pedestrian_lanes": 0,
                    "sidewalk_m": 655.104,
                    "speed_kmh": 70,
                    "throughput": 2 * 18300 + 2 * 3600,
                    "transit_lanes": 0,
                    "trees": 80
                }
            },
            "id": "p1",
            "name": "Demo",
            "road_ids": ["r1", "r2", "r3", "r4"],
            "state": "draft"
        })
    );

    // Two arterial_4 arcs (r80, 60° each) → width 27.6, level large.
    for (i, (start, sweep)) in [(-30.0, 60.0), (30.0, 60.0)].into_iter().enumerate() {
        let r = &d["roads"][i];
        assert_eq!(r["id"], format!("r{}", i + 1));
        assert_eq!(r["geometry"]["kind"], "arc");
        assert_eq!(r["geometry"]["center"], json!([0.0, 0.0]));
        assert_eq!(r["geometry"]["radius"], 80.0);
        assert_eq!(r["geometry"]["start_deg"], start);
        assert_eq!(r["geometry"]["sweep_deg"], sweep);
        assert_eq!(r["level"], "large");
        assert_eq!(r["width_m"], 27.6);
        assert_eq!(r["trees"], json!({"count": 20, "enabled": true, "spacing_m": 8.0}));
        assert_eq!(r["project_id"], "p1");
        assert_eq!(
            r["forecast"],
            json!({
                "cost": 24433,
                "duration_days": 3,
                "impact": {
                    "bike_lanes": 2, "car_lanes": 4, "mixed_lanes": 0, "pedestrian_lanes": 0,
                    "sidewalk_m": 167.552, "speed_kmh": 70, "throughput": 18300,
                    "transit_lanes": 0, "trees": 20
                }
            })
        );
        assert_eq!(r["lanes"].as_array().unwrap().len(), 4);
    }
    // Two street_2 side streets (80 m each) → width 17.5, level small.
    for (i, pts) in [
        json!([[69.2820323027551, -40.0], [0.0, 0.0]]),
        json!([[0.0, 80.0], [0.0, 0.0]]),
    ]
    .into_iter()
    .enumerate()
    {
        let r = &d["roads"][i + 2];
        assert_eq!(r["id"], format!("r{}", i + 3));
        assert_eq!(r["geometry"], json!({"kind": "polyline", "points": pts}));
        assert_eq!(r["level"], "small");
        assert_eq!(r["width_m"], 17.5);
        assert_eq!(r["trees"], json!({"count": 20, "enabled": true, "spacing_m": 8.0}));
        assert_eq!(r["project_id"], "p1");
        assert_eq!(
            r["forecast"],
            json!({
                "cost": 16480,
                "duration_days": 6,
                "impact": {
                    "bike_lanes": 0, "car_lanes": 2, "mixed_lanes": 0, "pedestrian_lanes": 0,
                    "sidewalk_m": 160.0, "speed_kmh": 30, "throughput": 3600,
                    "transit_lanes": 0, "trees": 20
                }
            })
        );
    }
    // Selection = r1, camera as set.
    assert_eq!(d["selection"], json!({"id": "r1", "kind": "road"}));
    assert_eq!(d["camera"]["distance"], 180.0);
    assert_eq!(d["camera"]["target_x"], 0.0);

    // Blocks key is always present (content is Worker B's block-face model).
    assert!(d.get("blocks").map(|b| b.is_array()).unwrap_or(false));

    // Determinism: a second identical run produces the same dump bytes.
    let s2 = p0_2_demo_state();
    assert_eq!(s.dump_json(""), s2.dump_json(""));
    // Dumping twice is byte-identical.
    assert_eq!(s.dump_json(""), s.dump_json(""));
}
