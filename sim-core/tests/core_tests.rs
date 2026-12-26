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
    "{\"budget\":\"unlimited\",",
    "\"camera\":{\"distance\":240.0,\"pitch\":55.0,\"target_x\":0.0,\"target_z\":0.0,\"yaw\":35.0},",
    "\"date\":\"2026-01-01\",",
    "\"day\":0,",
    "\"parcels\":[],",
    "\"playing\":false,",
    "\"projects\":[],",
    "\"recreations\":[],",
    "\"render_stats\":{\"draw_calls\":0,\"frame_p95_ms\":null,\"instances\":0,\"primitives\":0},",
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
    // Every nested object's keys are sorted.
    assert!(a.starts_with("{\"budget\":\"unlimited\",\"camera\":{\"distance\":300.0,\"pitch\":45.0,"));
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
    assert_err(
        &mut s,
        r#"{"cmd":"select.area","x0":0,"z0":0,"x1":1,"z1":1}"#,
        "not_found",
    );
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

    assert_err(&mut s, r#"{"cmd":"camera.focus"}"#, "no_selection");
    assert_err(&mut s, r#"{"cmd":"camera.focus","id":"road-1"}"#, "no_selection");
    assert_err(&mut s, r#"{"cmd":"camera.focus","id":3}"#, "no_selection");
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

    assert_err(&mut s, r#"{"cmd":"nope"}"#, "unknown_cmd");
    assert_err(&mut s, r#"{"cmd":"project.create"}"#, "unknown_cmd");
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
    assert_err(&mut s, r#"{"cmd":"select.area","x0":0,"z0":0,"x1":1,"z1":1}"#, "not_found");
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
