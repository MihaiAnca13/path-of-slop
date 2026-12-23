//! Path of Building's calculation code, run on several CPU cores at once.
//!
//! PoB's Lua code is not rewritten: each engine is a LuaJIT state that loads PoB headless
//! (`src/Ext/Engine/Boot.lua`) and answers JSON requests (`src/Ext/Engine/Engine.lua`).
//! This crate starts one engine per physical core and splits work such as node power
//! between them.
//!
//! By default every engine is a child process: this same program, started again as an
//! engine. A program that uses a [`Pool`] must therefore call [`run_worker_if_requested`]
//! first thing in `main`.

mod cores;
pub mod client;
mod lua;
mod memory;
mod pool;
mod uptime;
mod worker;

pub use cores::{default_engine_count, physical_core_count, DEFAULT_ENGINES_MAX};
pub use memory::{current as process_memory, ProcessMemory, PRIVATE_NAME as PRIVATE_MEMORY_NAME};
pub use worker::run_worker_if_requested;
pub use pool::{EngineMemory, GemOptions, GemPower, GemRow, NodePower, Pending, Pool, PoolConfig, PowerMax, PowerNode, PowerOptions, PowerProgress, PowerTiming};
pub use uptime::{UptimePlan, Weighted};

use std::fmt;
use std::path::{Path, PathBuf};

/// Lets shared assistant/offline tool code treat a [`Pool`] as a scratch engine link.
impl pob_tools::engine::EngineLink for Pool {
    fn load(&mut self, xml: &str, name: &str) -> std::result::Result<serde_json::Value, String> {
        self.load_build(xml, name).map_err(|error| error.to_string())
    }

    fn call(&mut self, request: &serde_json::Value) -> std::result::Result<serde_json::Value, String> {
        self.request(0, request).map_err(|error| error.to_string())
    }
}

/// Anything that went wrong, as a message for a person.
#[derive(Debug, Clone, PartialEq)]
pub struct Error(String);

impl Error {
    pub fn new(message: impl Into<String>) -> Error {
        Error(message.into())
    }
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for Error {}

pub type Result<T> = std::result::Result<T, Error>;

fn is_pob_root(dir: &Path) -> bool {
    dir.join("src").join("HeadlessWrapper.lua").is_file() && dir.join("src").join("Ext").join("Engine").join("Boot.lua").is_file()
}

/// Finds the PoB checkout: `explicit` if given, else the `POB_ROOT` variable, else the
/// nearest folder above the current directory or above this program that holds PoB's `src/`.
/// In a macOS app (`Path of Slop.app`) PoB's `src/` and `runtime/` are in `Contents/Resources`.
pub fn find_pob_root(explicit: Option<&Path>) -> Result<PathBuf> {
    if let Some(dir) = explicit {
        return if is_pob_root(dir) {
            Ok(dir.to_path_buf())
        } else {
            Err(Error::new(format!("{} is not a Path of Building checkout with src/Ext/Engine", dir.display())))
        };
    }
    if let Some(dir) = std::env::var_os("POB_ROOT").map(PathBuf::from) {
        return find_pob_root(Some(&dir));
    }
    let mut starts = Vec::new();
    if let Ok(dir) = std::env::current_dir() {
        starts.push(dir);
    }
    if let Ok(exe) = std::env::current_exe() {
        // The program is Contents/MacOS/path-of-slop
        #[cfg(target_os = "macos")]
        if let Some(resources) = exe.parent().and_then(Path::parent).map(|contents| contents.join("Resources")).filter(|dir| is_pob_root(dir)) {
            return Ok(resources);
        }
        starts.push(exe);
    }
    for start in starts {
        if let Some(root) = start.ancestors().find(|dir| is_pob_root(dir)) {
            return Ok(root.to_path_buf());
        }
    }
    Err(Error::new("can't find the Path of Building checkout: pass --pob <folder> or set POB_ROOT"))
}
