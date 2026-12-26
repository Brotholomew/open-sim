use std::panic::{catch_unwind, AssertUnwindSafe};

use godot::prelude::*;

/// Panic-safe JSON error envelope mirroring sim-core's dispatch error shape.
const PANIC_ENVELOPE: &str = r#"{"ok":false,"cmd":"","error":"internal","message":"panic"}"#;

/// Fallback payload for JSON-returning view/dump calls if sim-core panics.
const PANIC_EMPTY_JSON: &str = "{}";

#[derive(GodotClass)]
#[class(base=RefCounted)]
struct SimCore {
    base: Base<RefCounted>,
    state: sim_core::State,
}

#[godot_api]
impl IRefCounted for SimCore {
    fn init(base: Base<RefCounted>) -> Self {
        Self {
            base,
            state: sim_core::State::default(),
        }
    }
}

#[godot_api]
impl SimCore {
    /// Reset the simulation to a fresh world with the given seed.
    #[func]
    fn new_world(&mut self, seed: i64) {
        // Swallow any panic from sim-core; the old state may be partially updated,
        // but we never unwind across the GDExtension FFI boundary.
        let _ = catch_unwind(AssertUnwindSafe(|| {
            self.state.new_world(seed);
        }));
    }

    /// Execute one command object given as JSON text and return the reply text.
    #[func]
    fn dispatch(&mut self, cmd_json: GString) -> GString {
        let cmd = cmd_json.to_string();
        match catch_unwind(AssertUnwindSafe(|| self.state.dispatch(&cmd))) {
            Ok(reply) => GString::from(reply.as_str()),
            Err(_) => GString::from(PANIC_ENVELOPE),
        }
    }

    /// Return the current view state as JSON text.
    #[func]
    fn view_json(&self) -> GString {
        match catch_unwind(AssertUnwindSafe(|| self.state.view_json())) {
            Ok(view) => GString::from(view.as_str()),
            Err(_) => GString::from(PANIC_EMPTY_JSON),
        }
    }

    /// Return a dump serialization of the current state, given caller-supplied stats JSON.
    #[func]
    fn dump_json(&self, stats_json: GString) -> GString {
        let stats = stats_json.to_string();
        match catch_unwind(AssertUnwindSafe(|| self.state.dump_json(&stats))) {
            Ok(dump) => GString::from(dump.as_str()),
            Err(_) => GString::from(PANIC_EMPTY_JSON),
        }
    }

    /// Save the current state to a file, returning `{"ok":true,"bytes":N}` or an error envelope.
    #[func]
    fn save_file(&self, path: GString) -> GString {
        let path = path.to_string();
        match catch_unwind(AssertUnwindSafe(|| self.state.save_file(&path))) {
            Ok(reply) => GString::from(reply.as_str()),
            Err(_) => GString::from(PANIC_ENVELOPE),
        }
    }

    /// Load state from a file, returning a reply JSON text.
    #[func]
    fn load_file(&mut self, path: GString) -> GString {
        let path = path.to_string();
        match catch_unwind(AssertUnwindSafe(|| self.state.load_file(&path))) {
            Ok(reply) => GString::from(reply.as_str()),
            Err(_) => GString::from(PANIC_ENVELOPE),
        }
    }
}

struct SimCoreExtension;

#[gdextension]
unsafe impl ExtensionLibrary for SimCoreExtension {}
